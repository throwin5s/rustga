//! Comick — <https://comick.dev>, the site formerly at comick.io.
//!
//! Browse-only source. Comick's public catalog answers listing and search
//! requests, but `/v1.0/comic/{slug}/` and the chapter routes sit behind a
//! Cloudflare challenge for clients without a browser session, so the app
//! cannot open a series or list its chapters. [`Source::browse_only`] tells the
//! host to open these titles on comick.dev instead.
//!
//! Endpoints in use, from the official explorer at <https://api.comick.dev/docs/>:
//!
//! - `GET /top?media_type=manga&accept_mature_content=false` — homepage feeds.
//!   `trending`, `topFollowComics` and `topFollowNewComics` are objects keyed by
//!   window in days (`7`, `30`, `90`), which are the site's `7d` / `1m` / `3m`
//!   chips and apply to every ranked shelf at once.
//!
//! The shelves mirror the site's own rows, in its order: Recently Added (`news`)
//! and Completed (`completions`), which are bare arrays and share one section on
//! the site, then the ranked rows — Popular New Comics (`topFollowNewComics`,
//! the site calls it "Most Followed New Comics" on desktop and "Popular New
//! Comics" on a phone), Most Recent Popular and Most Followed.
//!
//! The lists the site renders are shorter than the raw feed: its content filter
//! leaves out suggestive and erotica rows, so rank 9 of a shelf is not the
//! ninth row of the feed. The same rows are skipped here, which is what keeps
//! the numbers lining up with the site's.
//!
//! - `GET /v1.0/search/?q=&page=&limit=` — public catalog search.
//!
//! Covers are `https://meo.comick.pictures/{b2key}`; a title's page is
//! `https://comick.dev/comic/{slug}`. Feed rows omit author, description and
//! status, so shelves show only what they carry; search rows carry more.

use serde_json::Value;

use crate::error::{Error, Result};
use crate::filters::FilterValues;
use crate::http::HttpSource;
use crate::models::{Chapter, Manga, MangaPage, MangaSection, MangaStatus, Page};
use crate::source::{Source, SourceInfo};

const BASE_URL: &str = "https://comick.dev";
const API_URL: &str = "https://api.comick.dev";

/// Search page size; the API caps pages at 50 results and 50 pages.
const SEARCH_LIMIT: i64 = 30;

/// The catalog feeds are edge-cached and cheap; stay polite all the same.
const RATE_LIMIT_MS: u64 = 300;

const LANGUAGE: &str = "en";

/// The site's window chips, labelled as it labels them, with the API's window
/// key in days beside each. The first is the default the site opens on.
const WINDOWS: [(&str, &str); 3] = [("7d", "7"), ("1m", "30"), ("3m", "90")];

/// Window every shelf falls back to when a host asks for one it does not have.
const DEFAULT_WINDOW: &str = WINDOWS[0].1;

pub struct Comick {
    info: SourceInfo,
    http: HttpSource,
}

impl Comick {
    pub fn new() -> Result<Self> {
        Ok(Self {
            info: SourceInfo::new("Comick", LANGUAGE, 1, BASE_URL),
            http: HttpSource::new(RATE_LIMIT_MS)?
                .with_header("Referer", &format!("{BASE_URL}/"))?,
        })
    }

    /// One request for every homepage feed.
    fn top(&self) -> Result<Value> {
        self.http.get_json(&format!(
            "{API_URL}/top?media_type=manga&accept_mature_content=false"
        ))
    }
}

impl Source for Comick {
    fn info(&self) -> &SourceInfo {
        &self.info
    }

    fn browse_only(&self) -> bool {
        true
    }

    /// The three shelves the Browse screen shows, in display order.
    fn sections(&self) -> Result<Vec<MangaSection>> {
        self.sections_at(0)
    }

    /// The site's `7d` / `1m` / `3m` chips.
    fn windows(&self) -> Vec<String> {
        WINDOWS
            .iter()
            .map(|(label, _)| (*label).to_owned())
            .collect()
    }

    fn sections_at(&self, window: usize) -> Result<Vec<MangaSection>> {
        let key = WINDOWS.get(window).map_or(DEFAULT_WINDOW, |(_, key)| *key);
        Ok(sections_from(&self.top()?, key))
    }

    fn popular(&self, page: i64) -> Result<MangaPage> {
        // The feed has no pagination; asking for another page would repeat it.
        if page > 1 {
            return Ok(MangaPage::single(Vec::new()));
        }
        Ok(MangaPage::single(feed_rows(
            &self.top()?,
            "trending",
            DEFAULT_WINDOW,
        )))
    }

    fn search(&self, query: &str, page: i64, _filters: &FilterValues) -> Result<MangaPage> {
        let query = query.trim();
        if query.is_empty() {
            return self.popular(page);
        }
        let page = page.max(1);
        let mut url = reqwest::Url::parse(&format!("{API_URL}/v1.0/search/"))
            .map_err(|error| Error::Url(error.to_string()))?;
        url.query_pairs_mut()
            .append_pair("q", query)
            .append_pair("page", &page.to_string())
            .append_pair("limit", &SEARCH_LIMIT.to_string());
        search_from(&self.http.get_json(url.as_str())?, page)
    }

    /// Listings already hold everything Comick exposes without a browser
    /// session, so there is nothing to fetch.
    fn details(&self, manga: &Manga) -> Result<Manga> {
        Ok(manga.clone())
    }

    fn chapters(&self, _manga: &Manga) -> Result<Vec<Chapter>> {
        Err(Error::Unsupported(
            "Comick chapters are only available on comick.dev",
        ))
    }

    fn pages(&self, _chapter: &Chapter) -> Result<Vec<Page>> {
        Err(Error::Unsupported(
            "Comick chapters are only available on comick.dev",
        ))
    }
}

/// Every shelf the site shows, skipping any feed the response omits or empties.
fn sections_from(body: &Value, window: &str) -> Vec<MangaSection> {
    [
        ("news", "Recently Added"),
        ("completions", "Completed"),
        ("topFollowNewComics", "Popular New Comics"),
        ("trending", "Most Recent Popular"),
        ("topFollowComics", "Most Followed"),
    ]
    .into_iter()
    .filter_map(|(key, title)| {
        let mangas = feed_rows(body, key, window);
        (!mangas.is_empty()).then(|| MangaSection {
            title: title.to_owned(),
            mangas,
        })
    })
    .collect()
}

fn feed_rows(body: &Value, key: &str, window: &str) -> Vec<Manga> {
    let Some(feed) = body.get(key) else {
        return Vec::new();
    };
    // With `type` and `day` the feed is a bare array; the homepage payload
    // keys every feed by window.
    let rows = feed
        .get(window)
        .and_then(Value::as_array)
        .or_else(|| feed.as_array());
    rows.map(|rows| {
        rows.iter()
            .filter(|row| is_permitted(row))
            .filter_map(manga_from_row)
            .collect()
    })
    .unwrap_or_default()
}

/// The site's content filter leaves suggestive and erotica titles out of its
/// ranked lists. Skipping the same rows keeps a shelf's numbering the site's.
fn is_permitted(row: &Value) -> bool {
    !matches!(
        row.get("content_rating").and_then(Value::as_str),
        Some("suggestive" | "erotica")
    )
}

/// The name the site shows for a row: its default title, or its only English
/// one, and otherwise the title the feed carries.
fn display_title(row: &Value, title: &str) -> String {
    let Some(titles) = row.get("md_titles").and_then(Value::as_array) else {
        return title.to_owned();
    };
    let default = titles
        .iter()
        .find(|entry| entry.get("is_default").and_then(Value::as_bool) == Some(true));
    let english: Vec<&Value> = titles
        .iter()
        .filter(|entry| {
            entry
                .get("lang")
                .and_then(Value::as_str)
                .is_some_and(|lang| lang.starts_with("en"))
        })
        .collect();
    let only_english = (english.len() == 1).then(|| english[0]);
    default
        .or(only_english)
        .and_then(|entry| text(entry, "title"))
        .unwrap_or_else(|| title.to_owned())
}

fn search_from(body: &Value, page: i64) -> Result<MangaPage> {
    let rows = body
        .as_array()
        .ok_or_else(|| Error::Parse("search reply is not an array".to_owned()))?;
    let mangas = rows.iter().filter_map(manga_from_row).collect();
    let has_next = rows.len() as i64 >= SEARCH_LIMIT && page < 50;
    Ok(MangaPage::new(mangas, has_next))
}

/// One catalog row, from either a feed or a search reply.
fn manga_from_row(row: &Value) -> Option<Manga> {
    let slug = row
        .get("slug")
        .and_then(Value::as_str)
        .filter(|slug| !slug.is_empty())?;
    let title = display_title(row, &text(row, "title")?);

    let mut manga = Manga::new(format!("{BASE_URL}/comic/{slug}"), title.clone());
    manga.thumbnail_url = cover_url(row);
    manga.description = text(row, "desc");
    manga.genre = genre_names(row);
    manga.status = status(row.get("status"));
    manga.year = year(row);
    manga.demographic = demographic(row.get("demographic"));
    manga.alt_titles = alt_titles(row, &title);
    manga.english_title = english_title(row, &title);
    Some(manga)
}

/// `meo.comick.pictures` is the stable cover host; `gpurl` is a fallback.
fn cover_url(row: &Value) -> Option<String> {
    let covers = row.get("md_covers").and_then(Value::as_array)?;
    let cover = covers.first()?;
    if let Some(key) = cover.get("b2key").and_then(Value::as_str) {
        if !key.is_empty() {
            return Some(format!("https://meo.comick.pictures/{key}"));
        }
    }
    cover
        .get("gpurl")
        .and_then(Value::as_str)
        .filter(|url| url.starts_with("https://"))
        .map(str::to_owned)
}

/// Genre names from the joined rows, preserving the site's order.
fn genre_names(row: &Value) -> Option<String> {
    let rows = row.get("md_comic_md_genres")?.as_array()?;
    let mut names = Vec::new();
    for genre in rows {
        let Some(name) = genre
            .get("md_genres")
            .and_then(|genre| genre.get("name"))
            .and_then(Value::as_str)
        else {
            continue;
        };
        if !names
            .iter()
            .any(|seen: &String| seen.eq_ignore_ascii_case(name))
        {
            names.push(name.to_owned());
        }
    }
    if names.is_empty() {
        None
    } else {
        Some(names.join(", "))
    }
}

/// Comick numbers demographics: 1 shounen, 2 shoujo, 3 seinen, 4 josei.
fn demographic(value: Option<&Value>) -> Option<String> {
    match value.and_then(Value::as_u64)? {
        1 => Some("Shounen".to_owned()),
        2 => Some("Shoujo".to_owned()),
        3 => Some("Seinen".to_owned()),
        4 => Some("Josei".to_owned()),
        _ => None,
    }
}

/// Comick's publication codes: 1 ongoing, 2 completed, 3 cancelled, 4 hiatus.
fn status(value: Option<&Value>) -> MangaStatus {
    match value.and_then(Value::as_u64) {
        Some(1) => MangaStatus::Ongoing,
        Some(2) => MangaStatus::Completed,
        Some(3) => MangaStatus::Cancelled,
        Some(4) => MangaStatus::OnHiatus,
        _ => MangaStatus::Unknown,
    }
}

fn year(row: &Value) -> Option<u16> {
    row.get("year")
        .and_then(Value::as_u64)
        .and_then(|year| u16::try_from(year).ok())
        .filter(|year| (1900..=2100).contains(year))
}

/// The series' English name from `md_titles`, when it is not already the name
/// the site shows. A default title that is English is that name, so there is
/// nothing to switch to and the answer is `None`.
fn english_title(row: &Value, title: &str) -> Option<String> {
    let is_english = |entry: &&Value| {
        entry
            .get("lang")
            .and_then(Value::as_str)
            .is_some_and(|lang| lang.starts_with("en"))
    };
    let titles = row.get("md_titles").and_then(Value::as_array)?;
    let chosen = titles
        .iter()
        .find(|entry| {
            is_english(entry) && entry.get("is_default").and_then(Value::as_bool) == Some(true)
        })
        .or_else(|| titles.iter().find(is_english))
        .and_then(|entry| text(entry, "title"))?;
    (!chosen.eq_ignore_ascii_case(title)).then_some(chosen)
}

/// Alternate names from `md_titles`, minus the display title and repeats.
fn alt_titles(row: &Value, title: &str) -> Vec<String> {
    let mut titles: Vec<String> = row
        .get("md_titles")
        .and_then(Value::as_array)
        .map(|rows| rows.iter().filter_map(|row| text(row, "title")).collect())
        .unwrap_or_default();
    titles.retain(|alt| !alt.eq_ignore_ascii_case(title));
    titles.sort_by_key(|alt| alt.to_lowercase());
    titles.dedup_by(|left, right| left.eq_ignore_ascii_case(right));
    titles
}

fn text(value: &Value, key: &str) -> Option<String> {
    value
        .get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_owned)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> Value {
        serde_json::json!({
            "trending": {"7": [{
                "slug": "invincible-mumu",
                "title": "Invincible Mumu",
                "demographic": 1,
                "md_comic_md_genres": [
                    {"md_genres": {"name": "Shounen"}},
                    {"md_genres": {"name": "Action"}}
                ],
                "md_covers": [{"b2key": "Krm1K5.jpg"}]
            }]},
            "topFollowComics": {"7": [{
                "slug": "solo-leveling",
                "title": "Solo Leveling",
                "demographic": 3,
                "md_covers": [{"b2key": "cover.jpg"}]
            }]},
            "topFollowNewComics": {"7": [{
                "slug": "new-title",
                "title": "New Title",
                "demographic": 2,
                "md_covers": [{"gpurl": "https://tmp2.comick.pictures/new.jpg"}]
            }]}
        })
    }

    #[test]
    fn reads_the_shelves_in_order() {
        let sections = sections_from(&fixture(), DEFAULT_WINDOW);
        assert_eq!(
            sections
                .iter()
                .map(|s| s.title.as_str())
                .collect::<Vec<_>>(),
            ["Popular New Comics", "Most Recent Popular", "Most Followed"]
        );

        let newcomer = &sections[0].mangas[0];
        assert_eq!(newcomer.title, "New Title");
        assert_eq!(
            newcomer.thumbnail_url.as_deref(),
            Some("https://tmp2.comick.pictures/new.jpg")
        );

        let trending = &sections[1].mangas[0];
        assert_eq!(trending.title, "Invincible Mumu");
        assert_eq!(trending.url, "https://comick.dev/comic/invincible-mumu");
        assert_eq!(
            trending.thumbnail_url.as_deref(),
            Some("https://meo.comick.pictures/Krm1K5.jpg")
        );
        assert_eq!(trending.genre.as_deref(), Some("Shounen, Action"));
        assert_eq!(trending.demographic.as_deref(), Some("Shounen"));
    }

    #[test]
    fn reads_search_metadata_and_pages() {
        let body = serde_json::json!([
            {
                "slug": "00-solo",
                "title": "Solo",
                "desc": "A description.",
                "status": 2,
                "year": 2021,
                "demographic": 3,
                "md_covers": [{"b2key": "eBMOo.jpg"}],
                "md_titles": [
                    {"title": "Solo Leveling", "lang": "en"},
                    {"title": "Only I Level Up", "lang": "en"},
                    {"title": "Solo", "lang": "en"}
                ]
            }
        ]);
        let page = search_from(&body, 1).unwrap();
        assert!(!page.has_next_page);
        let manga = &page.mangas[0];
        assert_eq!(manga.title, "Solo");
        assert_eq!(manga.description.as_deref(), Some("A description."));
        assert_eq!(manga.status, MangaStatus::Completed);
        assert_eq!(manga.year, Some(2021));
        assert_eq!(manga.demographic.as_deref(), Some("Seinen"));
        assert_eq!(manga.alt_titles, ["Only I Level Up", "Solo Leveling"]);
        assert_eq!(manga.english_title.as_deref(), Some("Solo Leveling"));
    }

    #[test]
    fn the_english_title_is_offered_only_when_it_differs() {
        assert_eq!(
            english_title(
                &serde_json::json!({"title": "Romaji", "md_titles": [
                    {"title": "The English Name", "lang": "en"}
                ]}),
                "Romaji"
            )
            .as_deref(),
            Some("The English Name")
        );
        // The site already shows the English name, so there is nothing to
        // switch to.
        assert_eq!(
            english_title(
                &serde_json::json!({"title": "The English Name", "md_titles": [
                    {"title": "The English Name", "lang": "en"},
                    {"title": "Another Name", "lang": "en"}
                ]}),
                "The English Name"
            ),
            None
        );
        // No English name at all.
        assert_eq!(
            english_title(
                &serde_json::json!({"title": "Romaji", "md_titles": [
                    {"title": "ロマジ", "lang": "ja"}
                ]}),
                "Romaji"
            ),
            None
        );
    }

    #[test]
    fn the_sites_content_filter_skips_suggestive_rows() {
        let body = serde_json::json!({
            "topFollowNewComics": {"7": [
                {"slug": "kept", "title": "Kept", "content_rating": "safe",
                 "md_covers": [{"b2key": "a.jpg"}]},
                {"slug": "suggestive", "title": "Suggestive",
                 "content_rating": "suggestive",
                 "md_covers": [{"b2key": "b.jpg"}]},
                {"slug": "erotica", "title": "Erotica", "content_rating": "erotica",
                 "md_covers": [{"b2key": "c.jpg"}]}
            ]}
        });
        let mangas = feed_rows(&body, "topFollowNewComics", DEFAULT_WINDOW);
        assert_eq!(mangas.len(), 1);
        assert_eq!(mangas[0].title, "Kept");
    }

    #[test]
    fn a_default_or_only_english_title_names_a_row() {
        assert_eq!(
            display_title(
                &serde_json::json!({"title": "Romaji", "md_titles": [
                    {"title": "The English Name", "lang": "en", "is_default": true}
                ]}),
                "Romaji"
            ),
            "The English Name"
        );
        assert_eq!(
            display_title(
                &serde_json::json!({"title": "Romaji", "md_titles": [
                    {"title": "The English Name", "lang": "en"}
                ]}),
                "Romaji"
            ),
            "The English Name"
        );
        // Two English names and no default: the feed's own title stands.
        assert_eq!(
            display_title(
                &serde_json::json!({"title": "Romaji", "md_titles": [
                    {"title": "One", "lang": "en"},
                    {"title": "Two", "lang": "en"}
                ]}),
                "Romaji"
            ),
            "Romaji"
        );
    }

    #[test]
    fn unknown_rows_are_skipped_and_status_codes_map() {
        assert!(manga_from_row(&serde_json::json!({"title": "No slug"})).is_none());
        assert_eq!(status(Some(&serde_json::json!(1))), MangaStatus::Ongoing);
        assert_eq!(status(Some(&serde_json::json!(4))), MangaStatus::OnHiatus);
        assert_eq!(status(None), MangaStatus::Unknown);
    }
}
