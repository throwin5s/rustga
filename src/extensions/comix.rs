//! Comix — <https://comix.to>.
//!
//! Listings and series metadata come from the public pages, which embed their
//! data in `script#initial-data`. Chapters, search, pages and page images come
//! from `/api/v1`, which rejects unsigned clients (`missing_token`).
//!
//! The site signs each API request with a per-build key compiled into its
//! `apicore-*.js` bundle. Mihon's extension reads that key by evaluating the
//! bundle in QuickJS, so this source does the same through the system
//! JavaScriptCore: fetch `main-*.js`, follow its `apicore-*.js` import,
//! evaluate it, and take the exported key with the 1088-byte material. The key
//! is cached and dropped once if the API answers `key_retired`/`invalid_token`.
//! Signing is SHA-256 with the key's two IVs; encrypted responses (`x-enc: 2`)
//! use a rotating XOR mask.
//!
//! The API also sits behind a Turnstile check at `/@waf/challenge`. A headless
//! client cannot pass it, so the host opens that page in its WebView and hands
//! the resulting `waf_pass`/`cf_clearance` cookies here through
//! [`Source::set_site_pass`], together with that WebView's user agent, since the
//! clearance is bound to it. Every API call then sends both. Without them the API
//! answers `captcha_required` and this source returns a message naming the check,
//! which the host turns into a button.
//!
//! Page images are served from CDN hosts that reject the site Referer, so they
//! are fetched with a client that sends none. Some pages arrive XOR-encoded
//! (`x-enc-seed`) or with a 5x5 tile shuffle (`x-scramble-grid`); both are undone
//! here. The tile scheme mirrors Mihon's `Descrambler.kt`.
//!
//! Endpoints:
//!
//! - `GET /` — homepage shelves (`queries` with `trending`, `follows` and
//!   `chapter_updated_at`).
//! - `GET /title/{hid}-{slug}` — series page with the detail object.
//! - `GET /api/v1/manga` — browse and search (`order[score]`, `keyword`, ...).
//! - `GET /api/v1/manga/{id}/chapters` — chapter list, `limit=100`.
//! - `GET /api/v1/chapters/{id}` — page list.

use std::collections::HashMap;
use std::sync::Mutex;
use std::time::Duration;

use scraper::{Html, Selector};
use serde_json::Value;

use crate::error::{Error, Result};
use crate::filters::FilterValues;
use crate::http::{join_url, HttpSource};
use crate::models::{parse_timestamp, Chapter, Manga, MangaPage, MangaSection, MangaStatus, Page};
use crate::source::{Source, SourceInfo};

const BASE_URL: &str = "https://comix.to";

/// The site is served through Cloudflare; keep requests well apart.
const RATE_LIMIT_MS: u64 = 300;

const LANGUAGE: &str = "en";

/// Chapters per API page; the site caps this at 100.
const CHAPTER_PAGE_LIMIT: u64 = 100;

/// A series with thousands of chapters should not turn one tap into a walk.
const CHAPTER_PAGE_CAP: u64 = 40;

/// Browse rows per page, matching the site's own layout.
const BROWSE_PAGE_LIMIT: u64 = 28;

/// Shown when the API wants its Turnstile pass. The host looks for this phrase
/// to offer the site-check button, so keep it stable.
const SITE_CHECK: &str =
    "Comix needs a browser check. Pass it once in the browser, then try again.";

/// A site check the host passed in its WebView.
struct Pass {
    cookie: String,
    user_agent: Option<String>,
}

pub struct Comix {
    info: SourceInfo,
    http: HttpSource,
    /// Page images reject the site Referer, so they use a bare client.
    assets: HttpSource,
    key: Mutex<Option<SiteKey>>,
    /// `waf_pass`, `cf_clearance` and the user agent that earned them.
    pass: Mutex<Option<Pass>>,
}

impl Comix {
    pub fn new() -> Result<Self> {
        Ok(Self {
            info: SourceInfo::new("Comix", LANGUAGE, 1, BASE_URL),
            http: HttpSource::new(RATE_LIMIT_MS)?
                .with_header("Referer", &format!("{BASE_URL}/"))?,
            assets: HttpSource::new(RATE_LIMIT_MS)?,
            key: Mutex::new(None),
            pass: Mutex::new(None),
        })
    }

    fn home(&self) -> Result<Value> {
        let body = self.http.get_text(BASE_URL)?;
        initial_data(&body)
    }

    /// The current signing key, evaluated from the site bundle on first use.
    fn site_key(&self) -> Result<SiteKey> {
        let mut cached = self
            .key
            .lock()
            .map_err(|_| Error::Parse("Comix key lock poisoned".to_owned()))?;
        if let Some(key) = cached.as_ref() {
            return Ok(key.clone());
        }
        let key = self.read_key()?;
        *cached = Some(key.clone());
        Ok(key)
    }

    fn forget_key(&self) {
        if let Ok(mut cached) = self.key.lock() {
            *cached = None;
        }
    }

    fn read_key(&self) -> Result<SiteKey> {
        let main_path = main_script(&self.http.get_text(BASE_URL)?)
            .ok_or_else(|| Error::Parse("Comix has no main script".to_owned()))?;
        let main_url = join_url(BASE_URL, &main_path)?;
        let main = self.http.get_text(&main_url)?;
        let apicore = apicore_script(&main)
            .ok_or_else(|| Error::Parse("Comix has no apicore script".to_owned()))?;
        let apicore_url = join_url(&main_url, &apicore)?;
        let source = self.http.get_text(&apicore_url)?;
        SiteKey::parse(&evaluate_key(&source)?)
    }

    fn headers(&self, referer: &str) -> Vec<(&str, String)> {
        let mut headers = vec![("Referer", referer.to_owned())];
        if let Ok(pass) = self.pass.lock() {
            if let Some(pass) = pass.as_ref() {
                headers.push(("Cookie", pass.cookie.clone()));
                if let Some(agent) = pass.user_agent.as_ref() {
                    headers.push(("User-Agent", agent.clone()));
                }
            }
        }
        headers
    }

    /// One signed API call. The site answers 403 for a slow client or a rebuilt
    /// key, so retry after a pause, then re-read the bundle once.
    fn api(&self, path: &str, params: &[(&str, String)], referer: &str) -> Result<Value> {
        match self.api_once(path, params, referer) {
            Ok(value) => return Ok(value),
            // A challenge is not transient: the host has to pass it.
            Err(Error::Parse(message)) => return Err(Error::Parse(message)),
            Err(_) => {}
        }
        std::thread::sleep(Duration::from_millis(1_500));
        if let Ok(value) = self.api_once(path, params, referer) {
            return Ok(value);
        }
        self.forget_key();
        self.api_once(path, params, referer)
    }

    fn api_once(&self, path: &str, params: &[(&str, String)], referer: &str) -> Result<Value> {
        let key = self.site_key()?;
        let canonical = canonical_request(path, params);
        let query = params
            .iter()
            .map(|(name, value)| format!("{name}={}", encode_query(value)))
            .collect::<Vec<_>>()
            .join("&");
        let url = format!("{BASE_URL}/api/v1{path}?{query}&_={}", key.sign(&canonical));
        let extra = self.headers(referer);
        let extra = extra
            .iter()
            .map(|(name, value)| (*name, value.as_str()))
            .collect::<Vec<_>>();
        let response = self.http.get_with_unchecked(&url, &extra)?;
        let status = response.status();
        let encrypted = response
            .headers()
            .get("x-enc")
            .and_then(|value| value.to_str().ok())
            == Some("2");
        let text = response.text()?;
        if !status.is_success() {
            let refusal: Value = serde_json::from_str(&text).unwrap_or(Value::Null);
            let code = refusal.get("error").and_then(Value::as_str).unwrap_or("");
            return Err(match code {
                "captcha_required" => Error::Parse(SITE_CHECK.to_owned()),
                // A retired key keeps the 403 shape so `api` rebuilds it.
                "key_retired" | "invalid_token" => Error::Http { status: 403, url },
                _ => Error::Http {
                    status: status.as_u16(),
                    url,
                },
            });
        }
        if !encrypted {
            return serde_json::from_str(&text).map_err(|error| Error::Parse(error.to_string()));
        }
        let body: Value =
            serde_json::from_str(&text).map_err(|error| Error::Parse(error.to_string()))?;
        let data = body
            .get("e")
            .and_then(Value::as_str)
            .ok_or_else(|| Error::Parse("Comix encrypted body has no payload".to_owned()))?;
        let plain = key.decrypt(data)?;
        serde_json::from_str(&plain).map_err(|error| Error::Parse(error.to_string()))
    }

    fn listing(&self, params: &[(&str, String)]) -> Result<MangaPage> {
        let value = self.api("/manga", params, &format!("{BASE_URL}/browse"))?;
        let result = value
            .get("result")
            .ok_or_else(|| Error::Parse("Comix listing has no result".to_owned()))?;
        let items = result
            .get("items")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        let page = result
            .pointer("/meta/page")
            .and_then(Value::as_u64)
            .unwrap_or(1);
        let last = result
            .pointer("/meta/lastPage")
            .and_then(Value::as_u64)
            .unwrap_or(page);
        Ok(MangaPage::new(
            items.iter().filter_map(list_manga).collect(),
            page < last,
        ))
    }

    fn browse(&self, page: i64, order: &str, keyword: Option<&str>) -> Result<MangaPage> {
        let page = page.max(1).to_string();
        let mut params: Vec<(&str, String)> = vec![
            (order_name(order), "desc".to_owned()),
            ("page", page),
            ("limit", BROWSE_PAGE_LIMIT.to_string()),
        ];
        if let Some(keyword) = keyword.filter(|text| !text.trim().is_empty()) {
            params.push(("keyword", keyword.trim().to_owned()));
        }
        self.listing(&params)
    }
}

/// `order[score]` / `order[chapter_updated_at]` need their name kept together;
/// the canonical form sorts on the part before the bracket.
fn order_name(order: &str) -> &'static str {
    match order {
        "chapter_updated_at" => "order[chapter_updated_at]",
        _ => "order[score]",
    }
}

impl Source for Comix {
    fn info(&self) -> &SourceInfo {
        &self.info
    }

    fn supports_latest(&self) -> bool {
        true
    }

    fn set_site_pass(&self, cookie: &str, user_agent: Option<&str>) {
        if let Ok(mut pass) = self.pass.lock() {
            *pass = (!cookie.trim().is_empty()).then(|| Pass {
                cookie: cookie.trim().to_owned(),
                user_agent: user_agent
                    .map(str::trim)
                    .filter(|agent| !agent.is_empty())
                    .map(str::to_owned),
            });
        }
    }

    /// The three homepage shelves, in display order.
    fn sections(&self) -> Result<Vec<MangaSection>> {
        Ok(sections_from(&self.home()?))
    }

    fn popular(&self, page: i64) -> Result<MangaPage> {
        self.browse(page, "score", None)
    }

    fn latest(&self, page: i64) -> Result<MangaPage> {
        self.browse(page, "chapter_updated_at", None)
    }

    fn search(&self, query: &str, page: i64, _filters: &FilterValues) -> Result<MangaPage> {
        self.browse(page, "score", Some(query))
    }

    fn details(&self, manga: &Manga) -> Result<Manga> {
        let url = join_url(BASE_URL, &manga.url)?;
        let body = self.http.get_text(&url)?;
        let data = initial_data(&body)?;
        let detail = data
            .get("queries")
            .and_then(Value::as_object)
            .and_then(|queries| {
                queries
                    .iter()
                    .find(|(key, _)| key.contains("\"detail\""))
                    .map(|(_, value)| value)
            })
            .ok_or_else(|| Error::Parse("missing Comix detail query".to_owned()))?;

        Ok(detail_manga(manga, detail))
    }

    fn chapters(&self, manga: &Manga) -> Result<Vec<Chapter>> {
        let series = series_id(&manga.url)?;
        let referer = join_url(BASE_URL, &manga.url)?;
        let mut chapters = Vec::new();
        let mut page = 1;
        loop {
            let value = self.api(
                &format!("/manga/{series}/chapters"),
                &[
                    ("page", page.to_string()),
                    ("limit", CHAPTER_PAGE_LIMIT.to_string()),
                    ("order[number]", "desc".to_owned()),
                    ("v", "0".to_owned()),
                    ("w", "0".to_owned()),
                ],
                &referer,
            )?;
            let result = value
                .get("result")
                .ok_or_else(|| Error::Parse("Comix chapters have no result".to_owned()))?;
            let items = result
                .get("items")
                .and_then(Value::as_array)
                .map(Vec::as_slice)
                .unwrap_or(&[]);
            if items.is_empty() {
                break;
            }
            chapters.extend(items.iter().filter_map(chapter_from));
            let last = result
                .pointer("/meta/lastPage")
                .and_then(Value::as_u64)
                .unwrap_or(page);
            if page >= last.min(CHAPTER_PAGE_CAP) {
                break;
            }
            // Paginating a chapter list too fast is what the site answers 403 to.
            std::thread::sleep(Duration::from_millis(2_500));
            page += 1;
        }
        Ok(chapters)
    }

    fn pages(&self, chapter: &Chapter) -> Result<Vec<Page>> {
        let id = chapter_id(&chapter.url)?;
        let referer = join_url(BASE_URL, &chapter.url)?;
        let value = self.api(
            &format!("/chapters/{id}"),
            &[("v", "0".to_owned()), ("w", "0".to_owned())],
            &referer,
        )?;
        let items = value
            .pointer("/result/pages/items")
            .and_then(Value::as_array)
            .ok_or_else(|| Error::Parse("Comix chapter has no pages".to_owned()))?;
        Ok(items
            .iter()
            .enumerate()
            .filter_map(|(index, row)| {
                let url = text(row, "url")?;
                Some(Page {
                    index,
                    image_url: Some(url.clone()),
                    url,
                })
            })
            .collect())
    }

    fn image(&self, page: &Page) -> Result<Vec<u8>> {
        let url = page.image_url.as_deref().unwrap_or(&page.url);
        let response = self.assets.get(url)?;
        let header = |name: &str| {
            response
                .headers()
                .get(name)
                .and_then(|value| value.to_str().ok())
                .map(str::to_owned)
        };
        let xor_seed = header("x-enc-seed").and_then(|text| text.parse::<i64>().ok());
        let xor_length = header("x-enc-len").and_then(|text| text.parse::<usize>().ok());
        let xor_algo = header("x-enc-algo");
        let grid = header("x-scramble-grid");
        let grid_seed = header("x-scramble-seed").and_then(|text| text.parse::<i64>().ok());
        let grid_algo = header("x-scramble-algo");
        let grid_hash = scramble_hash(header("x-scramble-hash").as_deref());
        let mut bytes = response.bytes()?.to_vec();

        if let (Some(seed), Some(length)) = (xor_seed, xor_length) {
            if seed != 0 {
                bytes = decode_xor(&bytes, seed as i32, length, xor_algo.as_deref());
            }
        }
        if grid.as_deref() == Some("5x5") {
            if let Some(seed) = grid_seed.filter(|seed| *seed != 0) {
                bytes = unscramble_grid(&bytes, seed as i32 ^ grid_hash, grid_algo.as_deref())?;
            }
        }
        Ok(bytes)
    }
}

/// A signing key: two SHA-256 IVs and the XOR mask for encrypted bodies.
#[derive(Clone)]
struct SiteKey {
    kid: String,
    inner: [u32; 8],
    outer: [u32; 8],
    mask: Vec<u8>,
}

impl SiteKey {
    /// `kid,byte,byte,...` with 1088 bytes: inner IV, outer IV, 1024-byte mask.
    fn parse(material: &str) -> Result<Self> {
        let (kid, rest) = material
            .split_once(',')
            .ok_or_else(|| Error::Parse("Comix key has no id".to_owned()))?;
        let bytes = rest
            .split(',')
            .map(str::parse::<u8>)
            .collect::<std::result::Result<Vec<_>, _>>()
            .map_err(|error| Error::Parse(format!("Comix key material: {error}")))?;
        if bytes.len() != 1088 {
            return Err(Error::Parse(format!(
                "Comix key material is {} bytes, expected 1088",
                bytes.len()
            )));
        }
        let words = |offset: usize| {
            let mut out = [0_u32; 8];
            for (index, word) in out.iter_mut().enumerate() {
                let start = offset + index * 4;
                *word = u32::from_be_bytes([
                    bytes[start],
                    bytes[start + 1],
                    bytes[start + 2],
                    bytes[start + 3],
                ]);
            }
            out
        };
        Ok(Self {
            kid: kid.to_owned(),
            inner: words(0),
            outer: words(32),
            mask: bytes[64..].to_vec(),
        })
    }

    fn sign(&self, canonical: &str) -> String {
        let inner = sha256_compress(&self.inner, canonical.as_bytes());
        let digest = sha256_compress(&self.outer, &inner);
        format!("{}.{}", self.kid, base64_url(&digest[..12]))
    }

    fn decrypt(&self, data: &str) -> Result<String> {
        let raw = base64_decode(data)?;
        if raw.len() < 2 {
            return Err(Error::Parse("Comix encrypted body is too short".to_owned()));
        }
        let rotation = (usize::from(raw[0]) << 8 | usize::from(raw[1])) % self.mask.len();
        let plain = raw[2..]
            .iter()
            .enumerate()
            .map(|(index, byte)| byte ^ self.mask[(rotation + index) % self.mask.len()])
            .collect::<Vec<_>>();
        String::from_utf8(plain).map_err(|error| Error::Parse(error.to_string()))
    }
}

/// SHA-256 compression with a caller-supplied initial state.
///
/// The site uses the standard schedule but its own IVs, so `sha2` cannot be
/// used. Padding follows the Kotlin extension, including its extra block.
fn sha256_compress(initial: &[u32; 8], message: &[u8]) -> Vec<u8> {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];

    let blocks = (message.len() + 8) / 64 + 1;
    let mut padded = vec![0_u8; blocks * 64];
    padded[..message.len()].copy_from_slice(message);
    padded[message.len()] = 0x80;
    let bit_length = (message.len() as u64 + 64) * 8;
    let end = padded.len();
    for index in 0..8 {
        padded[end - 1 - index] = (bit_length >> (8 * index)) as u8;
    }

    let mut state = *initial;
    for block in 0..blocks {
        let offset = block * 64;
        let mut schedule = [0_u32; 64];
        for (index, word) in schedule.iter_mut().take(16).enumerate() {
            let start = offset + index * 4;
            *word = u32::from_be_bytes([
                padded[start],
                padded[start + 1],
                padded[start + 2],
                padded[start + 3],
            ]);
        }
        for index in 16..64 {
            let s0 = schedule[index - 15].rotate_right(7)
                ^ schedule[index - 15].rotate_right(18)
                ^ (schedule[index - 15] >> 3);
            let s1 = schedule[index - 2].rotate_right(17)
                ^ schedule[index - 2].rotate_right(19)
                ^ (schedule[index - 2] >> 10);
            schedule[index] = schedule[index - 16]
                .wrapping_add(s0)
                .wrapping_add(schedule[index - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = state;
        for index in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let choice = (e & f) ^ ((!e) & g);
            let t1 = h
                .wrapping_add(s1)
                .wrapping_add(choice)
                .wrapping_add(K[index])
                .wrapping_add(schedule[index]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let majority = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(majority);
            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (slot, value) in state.iter_mut().zip([a, b, c, d, e, f, g, h]) {
            *slot = slot.wrapping_add(value);
        }
    }

    state.iter().flat_map(|word| word.to_be_bytes()).collect()
}

/// The canonical request string the site signs: path without `/api/v1`, then
/// parameters sorted by base name, nested name and array index.
fn canonical_request(path: &str, params: &[(&str, String)]) -> String {
    let mut indexes: HashMap<String, usize> = HashMap::new();
    let mut parts = Vec::with_capacity(params.len());
    for (name, value) in params {
        let base = name.split('[').next().unwrap_or(name).to_owned();
        if name.ends_with("[]") {
            let index = indexes.entry(base.clone()).or_insert(0);
            parts.push((
                base.clone(),
                String::new(),
                *index,
                format!("{base}[{}]={value}", *index),
            ));
            *index += 1;
        } else {
            let nested = name[base.len()..].to_owned();
            parts.push((base.clone(), nested, 0, format!("{name}={value}")));
        }
    }
    parts.sort_by(|left, right| {
        (left.0.as_str(), left.1.as_str(), left.2).cmp(&(
            right.0.as_str(),
            right.1.as_str(),
            right.2,
        ))
    });
    if parts.is_empty() {
        return path.to_owned();
    }
    format!(
        "{path}?{}",
        parts
            .iter()
            .map(|part| part.3.as_str())
            .collect::<Vec<_>>()
            .join("&")
    )
}

fn encode_query(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    for byte in value.bytes() {
        match byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(byte as char)
            }
            b' ' => out.push_str("%20"),
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

fn base64_url(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let b = [
            chunk[0],
            *chunk.get(1).unwrap_or(&0),
            *chunk.get(2).unwrap_or(&0),
        ];
        let joined = (u32::from(b[0]) << 16) | (u32::from(b[1]) << 8) | u32::from(b[2]);
        out.push(ALPHABET[(joined >> 18) as usize & 63] as char);
        out.push(ALPHABET[(joined >> 12) as usize & 63] as char);
        if chunk.len() > 1 {
            out.push(ALPHABET[(joined >> 6) as usize & 63] as char);
        }
        if chunk.len() > 2 {
            out.push(ALPHABET[joined as usize & 63] as char);
        }
    }
    out
}

fn base64_decode(text: &str) -> Result<Vec<u8>> {
    fn value(byte: u8) -> Option<u32> {
        match byte {
            b'A'..=b'Z' => Some(u32::from(byte - b'A')),
            b'a'..=b'z' => Some(u32::from(byte - b'a') + 26),
            b'0'..=b'9' => Some(u32::from(byte - b'0') + 52),
            b'+' | b'-' => Some(62),
            b'/' | b'_' => Some(63),
            _ => None,
        }
    }
    let mut out = Vec::with_capacity(text.len() / 4 * 3);
    let mut buffer = 0_u32;
    let mut bits = 0_u32;
    for byte in text.bytes() {
        let Some(value) = value(byte) else {
            if byte.is_ascii_whitespace() || byte == b'=' {
                continue;
            }
            return Err(Error::Parse("Comix body is not base64".to_owned()));
        };
        buffer = (buffer << 6) | value;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((buffer >> bits) as u8);
        }
    }
    Ok(out)
}

/// The site's signing key lives in the bundle imported by `main-*.js`.
fn main_script(body: &str) -> Option<String> {
    body.split("src=\"")
        .filter_map(|part| part.split('"').next())
        .find(|path| path.contains("/dist/main-") && path.ends_with(".js"))
        .map(str::to_owned)
}

fn apicore_script(main: &str) -> Option<String> {
    let start = main.find("apicore-")?;
    let rest = &main[start..];
    let end = rest.find('"').or_else(|| rest.find('\''))?;
    Some(rest[..end].to_owned())
}

/// Evaluates the API bundle the way Mihon's extension does and returns the
/// exported `kid` with its 1088 bytes of material.
fn evaluate_key(source: &str) -> Result<String> {
    let module = rewrite_module(source);
    let mut script = String::with_capacity(module.len() + PRELUDE.len() + FIND_KEY.len() + 32);
    script.push_str(PRELUDE);
    script.push_str("try{");
    script.push_str(&module);
    script.push_str("}catch(e){}");
    script.push_str(FIND_KEY);
    evaluate_js(&script)
}

/// Turns the bundle's `import{n as a,r as b,t as c}from"..."` and `export{}`
/// into plain script the embedded engine can evaluate without a module loader.
fn rewrite_module(source: &str) -> String {
    let mut out = source.to_owned();
    if let Some(start) = out.find("import{") {
        if let Some(close) = out[start..].find('}').map(|index| start + index) {
            let bindings = &out[start + "import{".len()..close];
            let names = bindings
                .split(',')
                .filter_map(|part| part.split(" as").nth(1).map(|name| name.trim().to_owned()))
                .collect::<Vec<_>>();
            if names.len() == 3 {
                let tail = out[close + 1..]
                    .find(';')
                    .map(|index| close + 1 + index + 1)
                    .unwrap_or(close + 1);
                let replacement = format!(
                    "const {}=globalThis.__n,{}=globalThis.__r,{}=globalThis.__t;",
                    names[0], names[1], names[2]
                );
                out.replace_range(start..tail, &replacement);
            }
        }
    }
    while let Some(start) = out.find("export{") {
        let Some(close) = out[start..].find('}').map(|index| start + index) else {
            break;
        };
        let mut end = close + 1;
        if out[end..].starts_with(';') {
            end += 1;
        }
        out.replace_range(start..end, "");
    }
    out
}

/// Module helpers the bundle expects from its bundler.
const PRELUDE: &str = r#"
globalThis.__t = (fn) => { let m; return () => (m || (fn((m = { exports: {} }).exports, m), fn = null), m.exports); };
globalThis.__n = (a, b) => { let c = {}; for (var d in a) Object.defineProperty(c, d, { get: a[d], enumerable: true }); return b || Object.defineProperty(c, Symbol.toStringTag, { value: 'Module' }), c; };
globalThis.__r = (a, b, c) => (c = a != null ? Object.create(Object.getPrototypeOf(a)) : {},
    ((t, e) => { if (e && typeof e === 'object' || typeof e === 'function') for (const k of Object.getOwnPropertyNames(e)) if (!Object.prototype.hasOwnProperty.call(t, k) && k !== 'default') Object.defineProperty(t, k, { get: () => e[k], enumerable: true }); return t; })(
        Object.defineProperty(c, 'default', { value: a, enumerable: true }), a));
"#;

/// Finds the exported key object by its shape, since every build renames it.
const FIND_KEY: &str = r#"
(() => {
    for (const name of Object.getOwnPropertyNames(globalThis)) {
        let value;
        try { value = globalThis[name]; } catch (e) { continue; }
        if (!value || typeof value !== 'object' || typeof value.kid !== 'string' || typeof value.material !== 'function') continue;
        const material = value.material();
        if (material && material.length === 1088) return value.kid + ',' + Array.from(material).join(',');
    }
    return null;
})()
"#;

/// Runs one script in a fresh JavaScriptCore context.
#[cfg(any(target_os = "macos", target_os = "ios"))]
fn evaluate_js(script: &str) -> Result<String> {
    use std::ffi::{c_char, CStr, CString};
    use std::os::raw::c_int;
    use std::ptr;

    type Ref = *mut std::ffi::c_void;

    #[link(name = "JavaScriptCore", kind = "framework")]
    extern "C" {
        fn JSGlobalContextCreate(global_object_class: Ref) -> Ref;
        fn JSGlobalContextRelease(context: Ref);
        fn JSStringCreateWithUTF8CString(string: *const c_char) -> Ref;
        fn JSStringRelease(string: Ref);
        fn JSStringGetMaximumUTF8CStringSize(string: Ref) -> usize;
        fn JSStringGetUTF8CString(string: Ref, buffer: *mut c_char, size: usize) -> usize;
        fn JSEvaluateScript(
            context: Ref,
            script: Ref,
            this_object: Ref,
            source_url: Ref,
            starting_line_number: c_int,
            exception: *mut Ref,
        ) -> Ref;
        fn JSValueIsString(context: Ref, value: Ref) -> bool;
        fn JSValueToStringCopy(context: Ref, value: Ref, exception: *mut Ref) -> Ref;
    }

    unsafe fn text(string: Ref) -> String {
        if string.is_null() {
            return String::new();
        }
        let size = JSStringGetMaximumUTF8CStringSize(string);
        let mut buffer = vec![0 as c_char; size];
        JSStringGetUTF8CString(string, buffer.as_mut_ptr(), size);
        CStr::from_ptr(buffer.as_ptr())
            .to_string_lossy()
            .into_owned()
    }

    let source =
        CString::new(script).map_err(|_| Error::Parse("Comix script contains a NUL".to_owned()))?;
    unsafe {
        let context = JSGlobalContextCreate(ptr::null_mut());
        if context.is_null() {
            return Err(Error::Parse(
                "Comix could not start a JS context".to_owned(),
            ));
        }
        let code = JSStringCreateWithUTF8CString(source.as_ptr());
        let mut exception = ptr::null_mut();
        let value = JSEvaluateScript(
            context,
            code,
            ptr::null_mut(),
            ptr::null_mut(),
            0,
            &mut exception,
        );
        JSStringRelease(code);
        let result = if !exception.is_null() {
            let message = JSValueToStringCopy(context, exception, ptr::null_mut());
            let detail = text(message);
            JSStringRelease(message);
            Err(Error::Parse(format!("Comix JS: {detail}")))
        } else if value.is_null() || !JSValueIsString(context, value) {
            Err(Error::Parse("Comix JS returned no key".to_owned()))
        } else {
            let string = JSValueToStringCopy(context, value, ptr::null_mut());
            let key = text(string);
            JSStringRelease(string);
            Ok(key)
        };
        JSGlobalContextRelease(context);
        result
    }
}

/// JavaScriptCore is only available on Apple platforms; elsewhere the key
/// cannot be read, so the API-backed parts report that instead of failing with
/// a bare HTTP error.
#[cfg(not(any(target_os = "macos", target_os = "ios")))]
fn evaluate_js(_script: &str) -> Result<String> {
    Err(Error::Unsupported("Comix API key on this platform"))
}

/// Undoes the XOR encoding a page image may arrive with.
fn decode_xor(bytes: &[u8], seed: i32, length: usize, algo: Option<&str>) -> Vec<u8> {
    if algo != Some("2") {
        return decode_lcg(bytes, seed, length);
    }
    let candidates = [
        decode_xorshift(bytes, seed | 1, length, false),
        decode_xorshift(bytes, seed, length, false),
        decode_xorshift(bytes, seed | 1, length, true),
        decode_lcg(bytes, seed, length),
    ];
    candidates
        .iter()
        .find(|candidate| has_image_signature(candidate))
        .cloned()
        .unwrap_or_else(|| candidates[0].clone())
}

fn decode_xorshift(bytes: &[u8], seed: i32, length: usize, high_byte: bool) -> Vec<u8> {
    let mut out = bytes.to_vec();
    let mut state = seed;
    for byte in out.iter_mut().take(length.min(bytes.len())) {
        state = next_xorshift(state);
        let key = if high_byte {
            (state as u32 >> 24) as u8
        } else {
            state as u8
        };
        *byte ^= key;
    }
    out
}

fn decode_lcg(bytes: &[u8], seed: i32, length: usize) -> Vec<u8> {
    let mut out = bytes.to_vec();
    let mut state = seed;
    for byte in out.iter_mut().take(length.min(bytes.len())) {
        state = state.wrapping_mul(1_000_005).wrapping_add(1_234_567_891);
        *byte ^= (state as u32 >> 24) as u8;
    }
    out
}

fn next_xorshift(state: i32) -> i32 {
    let mut next = state;
    next ^= next << 13;
    next ^= (next as u32 >> 17) as i32;
    next ^= next << 5;
    next
}

fn has_image_signature(bytes: &[u8]) -> bool {
    bytes.len() >= 12
        && (bytes.starts_with(b"RIFF") && &bytes[8..12] == b"WEBP"
            || bytes.starts_with(&[0xFF, 0xD8])
            || bytes.starts_with(b"\x89PNG"))
}

fn scramble_hash(hash: Option<&str>) -> i32 {
    match hash.map(str::trim) {
        Some("03632") => 58_414,
        Some("02900") => 117_532,
        _ => 0,
    }
}

/// Reassembles a 5x5 tile shuffle.
fn unscramble_grid(bytes: &[u8], seed: i32, algo: Option<&str>) -> Result<Vec<u8>> {
    const TILES: usize = 25;
    let image = image::load_from_memory(bytes)
        .map_err(|error| Error::Parse(format!("Comix page image: {error}")))?
        .to_rgba8();
    let (width, height) = image.dimensions();
    let tile_width = width / 5;
    let tile_height = height / 5;
    if tile_width == 0 || tile_height == 0 {
        return Ok(bytes.to_vec());
    }
    let order = if algo == Some("3") {
        shuffle(seed | 1, TILES, true)
    } else {
        shuffle(seed, TILES, false)
    };
    let mut out = image.clone();
    for (destination, source) in order.iter().enumerate() {
        let source = *source;
        let source_x = (source % 5) as u32 * tile_width;
        let source_y = (source / 5) as u32 * tile_height;
        let destination_x = (destination % 5) as u32 * tile_width;
        let destination_y = (destination / 5) as u32 * tile_height;
        for y in 0..tile_height {
            for x in 0..tile_width {
                let pixel = image.get_pixel(source_x + x, source_y + y);
                out.put_pixel(destination_x + x, destination_y + y, *pixel);
            }
        }
    }
    let mut encoded = std::io::Cursor::new(Vec::new());
    image::DynamicImage::ImageRgba8(out)
        .write_to(&mut encoded, image::ImageFormat::Jpeg)
        .map_err(|error| Error::Parse(format!("Comix page encode: {error}")))?;
    Ok(encoded.into_inner())
}

/// Fisher-Yates with the site's generator, then inverted so the result maps a
/// destination tile to the tile currently drawn there.
fn shuffle(seed: i32, count: usize, xorshift: bool) -> Vec<usize> {
    let mut order = (0..count).collect::<Vec<_>>();
    let mut state = seed;
    for index in (1..count).rev() {
        state = if xorshift {
            next_xorshift(state)
        } else {
            state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223)
        };
        let swap = state as u32 as usize % (index + 1);
        order.swap(index, swap);
    }
    let mut inverse = vec![0; count];
    for (index, tile) in order.iter().enumerate() {
        inverse[*tile] = index;
    }
    inverse
}

/// The numeric (or short) id a series URL starts with, used by the API.
fn series_id(url: &str) -> Result<String> {
    let slug = url
        .rsplit('/')
        .find(|part| !part.is_empty())
        .ok_or_else(|| Error::Parse("Comix series has no url".to_owned()))?;
    let id = slug.split('-').next().unwrap_or(slug);
    if id.is_empty() {
        return Err(Error::Parse("Comix series has no id".to_owned()));
    }
    Ok(id.to_owned())
}

/// Chapter URLs end in `{id}-chapter-{number}`.
fn chapter_id(url: &str) -> Result<String> {
    let last = url
        .rsplit('/')
        .find(|part| !part.is_empty())
        .ok_or_else(|| Error::Parse("Comix chapter has no url".to_owned()))?;
    let id = last.split("-chapter-").next().unwrap_or(last);
    if id.is_empty() {
        return Err(Error::Parse("Comix chapter has no id".to_owned()));
    }
    Ok(id.to_owned())
}

fn chapter_from(row: &Value) -> Option<Chapter> {
    let url = text(row, "url")?;
    let number = row.get("number").and_then(Value::as_f64);
    let name = text(row, "name").unwrap_or_else(|| match number {
        Some(number) if number.fract() == 0.0 => format!("Chapter {}", number as i64),
        Some(number) => format!("Chapter {number}"),
        None => "Chapter".to_owned(),
    });
    let scanlator = row
        .pointer("/group/name")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|name| !name.is_empty() && !name.eq_ignore_ascii_case("official"))
        .map(str::to_owned);
    let uploaded_at = text(row, "createdAt")
        .map(|stamp| parse_timestamp(&stamp))
        .unwrap_or(0);
    Some(Chapter {
        url,
        name,
        chapter_number: number.map(|number| number as f32),
        scanlator,
        uploaded_at,
    })
}

/// The JSON payload the site embeds in `script#initial-data`.
fn initial_data(body: &str) -> Result<Value> {
    let document = Html::parse_document(body);
    let selector = Selector::parse("script#initial-data").expect("static selector");
    let script = document
        .select(&selector)
        .next()
        .ok_or_else(|| Error::Parse("missing Comix initial-data".to_owned()))?;
    let text = script.text().collect::<String>();
    serde_json::from_str(&text).map_err(|error| Error::Parse(error.to_string()))
}

/// The homepage shelves. Each query key encodes its own request, so the
/// sections are found by what they ask for rather than by their position.
fn sections_from(home: &Value) -> Vec<MangaSection> {
    let Some(queries) = home.get("queries").and_then(Value::as_object) else {
        return Vec::new();
    };
    let shelves = [
        ("Trending", "\"type\":\"trending\""),
        ("Most Followed", "\"type\":\"follows\""),
        ("Latest Updates", "\"chapter_updated_at\""),
    ];

    shelves
        .iter()
        .filter_map(|(title, needle)| {
            let value = queries
                .iter()
                .find(|(key, _)| key.contains(needle))
                .map(|(_, value)| value)?;
            let rows = rows_of(value);
            if rows.is_empty() {
                return None;
            }
            let mangas = rows.iter().filter_map(list_manga).collect::<Vec<_>>();
            (!mangas.is_empty()).then(|| MangaSection {
                title: (*title).to_owned(),
                mangas,
            })
        })
        .collect()
}

/// A `manga/top` query answers an array; a `manga/list` query wraps its rows in
/// `items`. Accept either so a shape change loses one shelf, not the page.
fn rows_of(value: &Value) -> &[Value] {
    value
        .as_array()
        .map(Vec::as_slice)
        .or_else(|| {
            value
                .get("items")
                .and_then(Value::as_array)
                .map(Vec::as_slice)
        })
        .unwrap_or(&[])
}

/// A listing row from a shelf or from `/api/v1/manga`.
fn list_manga(row: &Value) -> Option<Manga> {
    let title = text(row, "title")?;
    let url = text(row, "url").or_else(|| text(row, "hid").map(|hid| format!("/title/{hid}")))?;
    let mut manga = Manga::new(url, title);
    manga.thumbnail_url = poster(row).and_then(|path| join_url(BASE_URL, &path).ok());
    manga.genre = named_list(row.get("genres"));
    manga.status = row
        .get("status")
        .and_then(Value::as_str)
        .map(status)
        .unwrap_or_default();
    manga.year = year(row);
    manga.alt_titles = alt_titles(row);
    Some(manga)
}

/// Full metadata from a series page, keeping the host's identifying URL.
fn detail_manga(listed: &Manga, detail: &Value) -> Manga {
    let mut manga = listed.clone();
    if let Some(title) = text(detail, "title") {
        manga.title = title;
    }
    manga.description = text(detail, "synopsis").or_else(|| text(detail, "description"));
    manga.author = named_list(detail.get("authors"));
    manga.artist = named_list(detail.get("artists"));
    manga.genre = named_list(detail.get("genres"));
    manga.tags = names(detail.get("tags"));
    manga.demographic = names(detail.get("demographics")).into_iter().next();
    manga.status = detail
        .get("status")
        .and_then(Value::as_str)
        .map(status)
        .unwrap_or(manga.status);
    manga.year = year(detail).or(manga.year);
    manga.end_year = text(detail, "endDate").and_then(|date| first_year(&date));
    manga.alt_titles = alt_titles(detail);
    manga.thumbnail_url = poster(detail)
        .and_then(|path| join_url(BASE_URL, &path).ok())
        .or(manga.thumbnail_url);
    manga
}

fn text(value: &Value, key: &str) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_owned)
}

/// The site's preferred cover for cards, falling back to the full one.
fn poster(value: &Value) -> Option<String> {
    let poster = value.get("poster")?;
    poster
        .get("medium")
        .and_then(Value::as_str)
        .or_else(|| poster.get("large").and_then(Value::as_str))
        .map(str::to_owned)
}

/// `genres`, `authors` and similar arrive as `[{ "title": "..." }]`.
fn names(value: Option<&Value>) -> Vec<String> {
    value
        .and_then(Value::as_array)
        .map(|rows| {
            rows.iter()
                .filter_map(|row| text(row, "title").or_else(|| text(row, "name")))
                .collect()
        })
        .unwrap_or_default()
}

fn named_list(value: Option<&Value>) -> Option<String> {
    let joined = names(value).join(", ");
    (!joined.is_empty()).then_some(joined)
}

fn alt_titles(value: &Value) -> Vec<String> {
    value
        .get("altTitles")
        .and_then(Value::as_array)
        .map(|rows| {
            rows.iter()
                .filter_map(Value::as_str)
                .map(str::to_owned)
                .collect()
        })
        .unwrap_or_default()
}

fn year(value: &Value) -> Option<u16> {
    value
        .get("year")
        .and_then(Value::as_u64)
        .and_then(|year| u16::try_from(year).ok())
        .filter(|year| (1900..=2100).contains(year))
        .or_else(|| text(value, "startDate").and_then(|date| first_year(&date)))
}

fn first_year(text: &str) -> Option<u16> {
    text.split(|character: char| !character.is_ascii_digit())
        .filter(|part| part.len() == 4)
        .find_map(|part| part.parse().ok())
        .filter(|year| (1900..=2100).contains(year))
}

fn status(value: &str) -> MangaStatus {
    match value.to_ascii_lowercase().as_str() {
        "releasing" => MangaStatus::Ongoing,
        "finished" => MangaStatus::Completed,
        "on_hiatus" => MangaStatus::OnHiatus,
        "discontinued" => MangaStatus::Cancelled,
        _ => MangaStatus::Unknown,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_initial_data_from_the_page() {
        let body = r#"<html><body>
            <script type="application/json" id="initial-data">{"page":"manga","queries":{}}</script>
        </body></html>"#;
        assert_eq!(initial_data(body).unwrap()["page"], "manga");
        assert!(initial_data("<html></html>").is_err());
    }

    #[test]
    fn builds_shelves_from_the_homepage_queries() {
        let home = serde_json::json!({
            "queries": {
                "[\"manga\",\"top\",{\"type\":\"trending\",\"days\":1,\"limit\":50}]": [
                    {"hid": "l9vj2", "title": "The Demon King",
                     "url": "/title/l9vj2-the-demon-king",
                     "poster": {"medium": "/images/covers/cover.jpg"},
                     "status": "releasing", "year": 2025}
                ],
                "[\"manga\",\"top\",{\"type\":\"follows\",\"days\":1,\"limit\":50}]": [
                    {"hid": "abc12", "title": "Followed", "poster": {}}
                ],
                "[\"manga\",\"list\",{\"scope\":\"hot\",\"order\":{\"chapter_updated_at\":\"desc\"},\"page\":1,\"limit\":31}]": {
                    "items": [
                        {"hid": "zzz11", "title": "Fresh Chapter",
                         "poster": {"large": "/images/covers/large.jpg"}}
                    ]
                }
            }
        });
        let sections = sections_from(&home);
        let titles = sections
            .iter()
            .map(|section| section.title.as_str())
            .collect::<Vec<_>>();
        assert_eq!(titles, ["Trending", "Most Followed", "Latest Updates"]);

        let trending = &sections[0].mangas[0];
        assert_eq!(trending.title, "The Demon King");
        assert_eq!(trending.url, "/title/l9vj2-the-demon-king");
        assert_eq!(
            trending.thumbnail_url.as_deref(),
            Some("https://comix.to/images/covers/cover.jpg")
        );
        assert_eq!(trending.status, MangaStatus::Ongoing);
        assert_eq!(trending.year, Some(2025));
        assert_eq!(sections[1].mangas[0].url, "/title/abc12");
        assert_eq!(
            sections[2].mangas[0].thumbnail_url.as_deref(),
            Some("https://comix.to/images/covers/large.jpg")
        );
    }

    #[test]
    fn reads_detail_metadata() {
        let listed = Manga::new("/title/0qzyd-the-pale-horse", "Old title");
        let detail = serde_json::json!({
            "title": "The Pale Horse",
            "synopsis": "A rumour, a witch and a pale horse.",
            "altTitles": ["Pale Horse"],
            "status": "finished",
            "year": 2011,
            "startDate": "2011",
            "endDate": "Nov 18, 2020",
            "poster": {"medium": "/images/covers/m.jpg", "large": "/images/covers/l.jpg"},
            "authors": [{"title": "Choo Hae-Yun"}],
            "artists": [{"title": "Choo Hae-Yun"}],
            "genres": [{"title": "Adventure"}, {"title": "Drama"}],
            "demographics": [{"title": "Josei"}],
            "tags": [{"title": "Full Color"}, {"title": "Long Strip"}]
        });
        let manga = detail_manga(&listed, &detail);
        assert_eq!(manga.url, listed.url);
        assert_eq!(manga.title, "The Pale Horse");
        assert_eq!(manga.author.as_deref(), Some("Choo Hae-Yun"));
        assert_eq!(manga.artist.as_deref(), Some("Choo Hae-Yun"));
        assert_eq!(manga.genre.as_deref(), Some("Adventure, Drama"));
        assert_eq!(manga.tags, ["Full Color", "Long Strip"]);
        assert_eq!(manga.demographic.as_deref(), Some("Josei"));
        assert_eq!(manga.status, MangaStatus::Completed);
        assert_eq!(manga.year, Some(2011));
        assert_eq!(manga.end_year, Some(2020));
        assert_eq!(manga.alt_titles, ["Pale Horse"]);
        assert_eq!(
            manga.description.as_deref(),
            Some("A rumour, a witch and a pale horse.")
        );
        assert_eq!(
            manga.thumbnail_url.as_deref(),
            Some("https://comix.to/images/covers/m.jpg")
        );
    }

    #[test]
    fn maps_site_statuses() {
        assert_eq!(status("releasing"), MangaStatus::Ongoing);
        assert_eq!(status("finished"), MangaStatus::Completed);
        assert_eq!(status("on_hiatus"), MangaStatus::OnHiatus);
        assert_eq!(status("discontinued"), MangaStatus::Cancelled);
        assert_eq!(status("not_yet_released"), MangaStatus::Unknown);
    }

    #[test]
    fn canonical_request_sorts_and_indexes() {
        let params = [
            ("page", "2".to_owned()),
            ("limit", "28".to_owned()),
            ("order[score]", "desc".to_owned()),
            ("genres_in[]", "12".to_owned()),
            ("genres_in[]", "30".to_owned()),
        ];
        assert_eq!(
            canonical_request("/manga", &params),
            "/manga?genres_in[0]=12&genres_in[1]=30&limit=28&order[score]=desc&page=2"
        );
        assert_eq!(canonical_request("/manga", &[]), "/manga");
    }

    #[test]
    fn keys_sign_and_decrypt() {
        let mut material = vec![0_u8; 1088];
        for (index, byte) in material.iter_mut().enumerate() {
            *byte = (index * 7 % 251) as u8;
        }
        let encoded = material
            .iter()
            .map(u8::to_string)
            .collect::<Vec<_>>()
            .join(",");
        let key = SiteKey::parse(&format!("kid1,{encoded}")).unwrap();

        // Expected value from the reference implementation; the site's padding
        // is not standard SHA-256, so a stock vector cannot be used here.
        assert_eq!(key.sign("/manga?page=1"), "kid1.rrrRKtYS9Vzd7Fph");

        let plain = "{\"result\":true}";
        let rotation = 7_usize;
        let mut payload = vec![(rotation >> 8) as u8, rotation as u8];
        payload.extend(
            plain
                .as_bytes()
                .iter()
                .enumerate()
                .map(|(index, byte)| byte ^ key.mask[(rotation + index) % key.mask.len()]),
        );
        assert_eq!(key.decrypt(&base64_url(&payload)).unwrap(), plain);
    }

    #[test]
    fn reads_chapter_ids_from_urls() {
        assert_eq!(
            chapter_id("/title/70732-slug/11874919-chapter-97").unwrap(),
            "11874919"
        );
        assert_eq!(series_id("/title/70732-slug").unwrap(), "70732");
        assert_eq!(series_id("/title/g2rk-on-the-way").unwrap(), "g2rk");
    }

    #[test]
    fn maps_chapter_rows() {
        let row = serde_json::json!({
            "id": 11874919,
            "number": 97.5,
            "name": "",
            "url": "/title/70732-slug/11874919-chapter-97",
            "group": {"name": "Official"},
            "createdAt": "2026-11-27T10:00:00Z"
        });
        let chapter = chapter_from(&row).unwrap();
        assert_eq!(chapter.name, "Chapter 97.5");
        assert_eq!(chapter.chapter_number, Some(97.5));
        assert_eq!(chapter.scanlator, None);
        assert_eq!(chapter.uploaded_at, 1_795_773_600);
    }

    /// Encoding a header with the LCG and decoding it again must round-trip.
    #[test]
    fn xor_decoding_round_trips() {
        let seed = 1234_i32;
        let plain = b"\xFF\xD8\xFFsome jpeg bytes".to_vec();
        let mut encoded = plain.clone();
        let mut state = seed;
        for byte in encoded.iter_mut() {
            state = state.wrapping_mul(1_000_005).wrapping_add(1_234_567_891);
            *byte ^= (state as u32 >> 24) as u8;
        }
        assert_eq!(decode_lcg(&encoded, seed, plain.len()), plain);
        assert!(has_image_signature(&decode_lcg(
            &encoded,
            seed,
            plain.len()
        )));
    }
}
