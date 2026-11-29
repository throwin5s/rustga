//! Comix — <https://comix.to>.
//!
//! Browse-only source. Comix renders its catalogue feeds and series metadata
//! into a `script#initial-data` JSON block on every page, so listings and
//! details need no special client. Search, chapter lists and page images come
//! from `/api/v1`. Reading there is possible in principle — the Mihon extension
//! shows how: the per-build signing key is exported by `apicore-*.js` (reach it
//! through the `main-*.js` import), requests are signed with SHA-256 over a
//! canonical query using the key's two IVs, encrypted bodies (`x-enc: 2`) are a
//! rotating XOR mask, and pages can arrive XOR-encoded or tile-shuffled. But the
//! site answers `captcha_required` (a Turnstile challenge at `/@waf/challenge`)
//! as soon as the API is used without a `waf_pass` cookie, and that check needs
//! a real browser. Until the host can open a WebView, pass the challenge and
//! share the cookie, this source stays on the public pages and lets the host
//! open a title on comix.to for chapters, like Comick.
//!
//! Endpoints in use:
//!
//! - `GET /` — homepage, whose `queries` carry the trending, most-followed and
//!   latest-update shelves.
//! - `GET /title/{hid}-{slug}` — series page, whose `queries` carry the detail
//!   object used for the library and the metadata rows.
//!
//! A row's `url` is already `/title/{hid}-{slug}`; `poster.medium` and
//! `poster.large` are site-absolute cover paths. Status names and genre/tag
//! shapes match what the site's own client consumes.

use scraper::{Html, Selector};
use serde_json::Value;

use crate::error::{Error, Result};
use crate::filters::FilterValues;
use crate::http::{join_url, HttpSource};
use crate::models::{Chapter, Manga, MangaPage, MangaSection, MangaStatus, Page};
use crate::source::{Source, SourceInfo};

const BASE_URL: &str = "https://comix.to";

/// The site is served through Cloudflare; keep requests well apart.
const RATE_LIMIT_MS: u64 = 300;

const LANGUAGE: &str = "en";

pub struct Comix {
    info: SourceInfo,
    http: HttpSource,
}

impl Comix {
    pub fn new() -> Result<Self> {
        Ok(Self {
            info: SourceInfo::new("Comix", LANGUAGE, 1, BASE_URL),
            http: HttpSource::new(RATE_LIMIT_MS)?
                .with_header("Referer", &format!("{BASE_URL}/"))?,
        })
    }

    fn home(&self) -> Result<Value> {
        let body = self.http.get_text(&format!("{BASE_URL}/"))?;
        initial_data(&body)
    }
}

impl Source for Comix {
    fn info(&self) -> &SourceInfo {
        &self.info
    }

    fn browse_only(&self) -> bool {
        true
    }

    /// The three homepage shelves, in display order.
    fn sections(&self) -> Result<Vec<MangaSection>> {
        Ok(sections_from(&self.home()?))
    }

    fn popular(&self, page: i64) -> Result<MangaPage> {
        if page > 1 {
            return Ok(MangaPage::single(Vec::new()));
        }
        let sections = self.sections()?;
        Ok(MangaPage::single(
            sections
                .into_iter()
                .find(|section| section.title == "Trending")
                .map(|section| section.mangas)
                .unwrap_or_default(),
        ))
    }

    fn latest(&self, page: i64) -> Result<MangaPage> {
        if page > 1 {
            return Ok(MangaPage::single(Vec::new()));
        }
        let sections = self.sections()?;
        Ok(MangaPage::single(
            sections
                .into_iter()
                .find(|section| section.title == "Latest Updates")
                .map(|section| section.mangas)
                .unwrap_or_default(),
        ))
    }

    fn search(&self, _query: &str, _page: i64, _filters: &FilterValues) -> Result<MangaPage> {
        Err(Error::Unsupported(
            "Comix search is only available on comix.to",
        ))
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

    fn chapters(&self, _manga: &Manga) -> Result<Vec<Chapter>> {
        Err(Error::Unsupported(
            "Comix chapters are only available on comix.to",
        ))
    }

    fn pages(&self, _chapter: &Chapter) -> Result<Vec<Page>> {
        Err(Error::Unsupported(
            "Comix pages are only available on comix.to",
        ))
    }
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

/// A listing row from a shelf.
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
}
