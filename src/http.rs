//! HTTP plumbing shared by sources.
//!
//! Two ways out of a site's browser check live here. The host can hand a source
//! the cookies its own WebView earned ([`crate::source::Source::set_site_pass`]),
//! and the host can point the whole core at a FlareSolverr-compatible service
//! ([`set_solver`]), which solves the check on its own machine. A solved check
//! is then reused for that host, page images included, until the site refuses
//! it again.

use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use reqwest::blocking::{Client, Response};
use reqwest::header::{HeaderMap, HeaderName, HeaderValue, ACCEPT};

use crate::error::{Error, Result};

/// Browser-like user agent; most reader sites reject a bare `reqwest` one.
pub const DEFAULT_USER_AGENT: &str = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) \
AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36";

/// Cookies and the user agent they were earned by, for one site.
#[derive(Clone)]
pub struct SitePass {
    cookie: HeaderValue,
    user_agent: Option<HeaderValue>,
}

/// A FlareSolverr-compatible challenge service, pointed at by the host.
///
/// Nothing here needs a Mac or a browser process: the client is one HTTP call,
/// so the same code serves a desktop and a phone, and a phone — which cannot
/// run a browser for a site's check — reaches a solver someone else runs.
#[derive(Clone, Debug)]
pub struct Solver {
    endpoint: String,
    key: Option<String>,
}

impl Solver {
    /// `endpoint` may be the service's root or its `/v1`; `key` is sent as a
    /// bearer token, for the forks that ask for one.
    pub fn new(endpoint: &str, key: Option<&str>) -> Result<Self> {
        let url = reqwest::Url::parse(endpoint.trim())
            .map_err(|error| Error::Url(format!("{endpoint}: {error}")))?;
        if !matches!(url.scheme(), "http" | "https") {
            return Err(Error::Url(endpoint.to_owned()));
        }
        let endpoint = if matches!(url.path(), "" | "/") {
            url.join("v1")
                .map_err(|error| Error::Url(format!("{endpoint}: {error}")))?
        } else {
            url
        };
        Ok(Self {
            endpoint: endpoint.to_string(),
            key: key
                .map(str::trim)
                .filter(|key| !key.is_empty())
                .map(str::to_owned),
        })
    }

    /// Solve one page. The reply carries the cookies and the user agent of the
    /// browser that passed the check, and the site binds both to each other.
    fn solve(&self, url: &str) -> Result<SitePass> {
        let client = Client::builder().timeout(Duration::from_secs(75)).build()?;
        let body = serde_json::json!({
            "cmd": "request.get",
            "url": url,
            "maxTimeout": 60_000,
        });
        let mut request = client.post(&self.endpoint).json(&body);
        if let Some(key) = self.key.as_deref() {
            request = request.bearer_auth(key);
        }
        let reply: serde_json::Value = request.send()?.json()?;
        if reply.get("status").and_then(serde_json::Value::as_str) != Some("ok") {
            return Err(Error::Parse(format!(
                "challenge service: {}",
                reply
                    .get("message")
                    .and_then(serde_json::Value::as_str)
                    .unwrap_or("no reason given")
            )));
        }
        reply
            .get("solution")
            .and_then(solution_pass)
            .ok_or_else(|| Error::Parse("challenge service solved no cookies".to_owned()))
    }
}

/// The host's challenge service, one for every source. `None` until the host
/// configures one, which is the usual case: its own WebView passes checks.
static SOLVER: Mutex<Option<Solver>> = Mutex::new(None);

/// Points every source at a FlareSolverr-compatible service, or removes it with
/// an empty endpoint.
pub fn set_solver(endpoint: Option<&str>, key: Option<&str>) -> Result<()> {
    let mut solver = SOLVER.lock().unwrap_or_else(|error| error.into_inner());
    *solver = match endpoint
        .map(str::trim)
        .filter(|endpoint| !endpoint.is_empty())
    {
        Some(endpoint) => Some(Solver::new(endpoint, key)?),
        None => None,
    };
    Ok(())
}

/// Whether this process answers `--verify-mangaball`, the flag that opens a
/// browser for the one check no headless client can pass.
///
/// That flag belongs to this crate's own binary, which only the egui host
/// implements. The SwiftUI host links the core as a library, so its executable
/// has no such flag: running it again would start a second copy of the app and
/// wait on it forever, holding the request that asked for the check. The
/// browser is therefore opt-in from the binary that implements it; every other
/// host answers checks in its own WebView.
static VERIFIER: AtomicBool = AtomicBool::new(false);

/// Lets the binary that handles `--verify-mangaball` open the verification
/// browser for a site check. Off by default.
pub fn set_verifier_process(enabled: bool) {
    VERIFIER.store(enabled, Ordering::Relaxed);
}

#[cfg(target_os = "macos")]
fn verifier_process() -> bool {
    VERIFIER.load(Ordering::Relaxed)
}

/// One solved page from the configured service, if there is one and it works.
///
/// A service that cannot solve leaves the refusal to the caller, which turns it
/// into the host's own check button: a small solver on a home connection is
/// refused more often than the phone or the Mac asking directly.
fn solve(url: &str) -> Option<SitePass> {
    let solver = SOLVER
        .lock()
        .unwrap_or_else(|error| error.into_inner())
        .clone()?;
    solver.solve(url).ok()
}

/// Cookies and user agent from a solver reply's `solution` object.
fn solution_pass(solution: &serde_json::Value) -> Option<SitePass> {
    let cookie = solution
        .get("cookies")?
        .as_array()?
        .iter()
        .filter_map(|cookie| {
            let name = cookie.get("name")?.as_str()?;
            let value = cookie.get("value")?.as_str()?;
            Some(format!("{name}={value}"))
        })
        .collect::<Vec<_>>()
        .join("; ");
    if cookie.is_empty() {
        return None;
    }
    Some(SitePass {
        cookie: HeaderValue::from_str(&cookie).ok()?,
        user_agent: solution
            .get("userAgent")
            .and_then(serde_json::Value::as_str)
            .and_then(|agent| HeaderValue::from_str(agent).ok()),
    })
}

/// Whether a reply is a site's browser check rather than its answer.
fn challenged(response: &Response) -> bool {
    response.status() == reqwest::StatusCode::FORBIDDEN
        && response
            .headers()
            .get("cf-mitigated")
            .is_some_and(|value| value == "challenge")
}

/// Per-source HTTP client.
///
/// Owns the source's headers and its rate limit (Mihon's `rateLimit`, given in
/// milliseconds) so extensions only describe *what* to request, never how fast.
/// Requests from one source are serialised by the limiter, which is what a site
/// rate limit is supposed to mean.
pub struct HttpSource {
    client: Client,
    headers: HeaderMap,
    rate_limit: Duration,
    last_request: Mutex<Option<Instant>>,
    clearance: Mutex<(bool, Option<HeaderValue>)>,
    /// Solved checks by host, kept until the site refuses them again.
    solved: Mutex<HashMap<String, SitePass>>,
}

impl HttpSource {
    /// Client with the shared user agent and a 30 second timeout.
    pub fn new(rate_limit_ms: u64) -> Result<Self> {
        let client = Client::builder()
            .user_agent(DEFAULT_USER_AGENT)
            .timeout(Duration::from_secs(30))
            .build()?;
        Self::with_client(client, rate_limit_ms)
    }

    pub fn with_client(client: Client, rate_limit_ms: u64) -> Result<Self> {
        let mut headers = HeaderMap::new();
        headers.insert(
            ACCEPT,
            HeaderValue::from_static(
                "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            ),
        );
        Ok(Self {
            client,
            headers,
            rate_limit: Duration::from_millis(rate_limit_ms),
            last_request: Mutex::new(None),
            clearance: Mutex::new((false, None)),
            solved: Mutex::new(HashMap::new()),
        })
    }

    /// Builder-style header, e.g. a `Referer` the site requires.
    pub fn with_header(mut self, name: &str, value: &str) -> Result<Self> {
        self.set_header(name, value)?;
        Ok(self)
    }

    pub fn set_header(&mut self, name: &str, value: &str) -> Result<()> {
        let header_name =
            HeaderName::from_bytes(name.as_bytes()).map_err(|_| Error::Header(name.to_owned()))?;
        let header_value =
            HeaderValue::from_str(value).map_err(|_| Error::Header(name.to_owned()))?;
        self.headers.insert(header_name, header_value);
        Ok(())
    }

    pub fn headers(&self) -> &HeaderMap {
        &self.headers
    }

    /// GET with the source's headers and rate limit applied.
    pub fn get(&self, url: &str) -> Result<Response> {
        self.get_with_headers(url, self.headers.clone())
    }

    /// GET with extra headers (a per-request Referer or Cookie) merged over the
    /// source's own.
    pub fn get_with(&self, url: &str, extra: &[(&str, &str)]) -> Result<Response> {
        self.get_with_headers(url, self.headers_with(extra))
    }

    /// GET that hands back refusals instead of an error, so a caller can read
    /// the site's reason (a challenge, a retired token) from the body.
    pub fn get_with_unchecked(&self, url: &str, extra: &[(&str, &str)]) -> Result<Response> {
        self.throttle();
        Ok(self
            .client
            .get(url)
            .headers(self.headers_with(extra))
            .send()?)
    }

    fn headers_with(&self, extra: &[(&str, &str)]) -> HeaderMap {
        let mut headers = self.headers.clone();
        for (name, value) in extra {
            if let (Ok(name), Ok(value)) = (
                HeaderName::from_bytes(name.as_bytes()),
                HeaderValue::from_str(value),
            ) {
                headers.insert(name, value);
            }
        }
        headers
    }

    fn get_with_headers(&self, url: &str, mut headers: HeaderMap) -> Result<Response> {
        self.throttle();
        let host = reqwest::Url::parse(url)
            .ok()
            .and_then(|url| url.host_str().map(str::to_owned));
        let protected = host.as_deref() == Some("bulbasaur.poke-black-and-white.net");
        let clearance = protected.then(|| self.clearance.lock().unwrap_or_else(|e| e.into_inner()));
        // Only the macOS verifier updates the cached pass; every other target
        // only reads it, so the binding is made mutable there alone.
        #[cfg(target_os = "macos")]
        let mut clearance = clearance;
        // A solved check for this host rides on every request, the page images
        // included, unless the source sends a pass of its own.
        if let Some(pass) = host.as_deref().and_then(|host| self.solved_pass(host)) {
            if !headers.contains_key(reqwest::header::COOKIE) {
                headers.insert(reqwest::header::COOKIE, pass.cookie);
            }
            if let Some(agent) = pass.user_agent {
                headers.insert(reqwest::header::USER_AGENT, agent);
            }
        }
        if let Some((_, Some(cookie))) = clearance.as_deref() {
            headers.insert(reqwest::header::COOKIE, cookie.clone());
        }
        let mut response = self.client.get(url).headers(headers.clone()).send()?;
        if challenged(&response) {
            // The host's challenge service first, when it configured one.
            if let Some(pass) = solve(url) {
                headers.insert(reqwest::header::COOKIE, pass.cookie.clone());
                if let Some(agent) = pass.user_agent.clone() {
                    headers.insert(reqwest::header::USER_AGENT, agent);
                }
                if let (Some(host), Ok(mut solved)) = (host.as_ref(), self.solved.lock()) {
                    solved.insert(host.clone(), pass);
                }
                response = self.client.get(url).headers(headers.clone()).send()?;
            }
            // Then MangaBall's own browser, on the Mac only, and only from the
            // binary that answers the flag it runs.
            #[cfg(target_os = "macos")]
            if let Some(state) = clearance.as_deref_mut() {
                if !state.0 && verifier_process() {
                    state.0 = true;
                    if let Ok(output) = std::env::current_exe().and_then(|exe| {
                        std::process::Command::new(exe)
                            .arg("--verify-mangaball")
                            .arg(url)
                            .output()
                    }) {
                        if output.status.success() {
                            if let Ok(cookie) = HeaderValue::from_bytes(&output.stdout) {
                                headers.insert(reqwest::header::COOKIE, cookie.clone());
                                state.1 = Some(cookie);
                                response = self.client.get(url).headers(headers).send()?;
                            }
                        }
                    }
                }
            }
        }
        check_status(response, url)
    }

    fn solved_pass(&self, host: &str) -> Option<SitePass> {
        self.solved
            .lock()
            .ok()
            .and_then(|solved| solved.get(host).cloned())
    }

    pub fn get_text(&self, url: &str) -> Result<String> {
        Ok(self.get(url)?.text()?)
    }

    pub fn get_json(&self, url: &str) -> Result<serde_json::Value> {
        let mut headers = self.headers.clone();
        headers.insert(
            ACCEPT,
            HeaderValue::from_static("application/json, text/plain, */*"),
        );
        Ok(self.get_with_headers(url, headers)?.json()?)
    }

    pub fn get_bytes(&self, url: &str) -> Result<Vec<u8>> {
        Ok(self.get(url)?.bytes()?.to_vec())
    }

    /// POST a JSON body, with the same headers and rate limit as `get`.
    pub fn post_json(&self, url: &str, body: &serde_json::Value) -> Result<serde_json::Value> {
        self.throttle();
        let mut headers = self.headers.clone();
        headers.insert(ACCEPT, HeaderValue::from_static("application/json"));
        let response = self.client.post(url).headers(headers).json(body).send()?;
        Ok(check_status(response, url)?.json()?)
    }

    fn throttle(&self) {
        if self.rate_limit.is_zero() {
            return;
        }
        let mut last = self
            .last_request
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if let Some(previous) = *last {
            let elapsed = previous.elapsed();
            if elapsed < self.rate_limit {
                std::thread::sleep(self.rate_limit - elapsed);
            }
        }
        *last = Some(Instant::now());
    }
}

fn check_status(response: Response, url: &str) -> Result<Response> {
    let status = response.status();
    if !status.is_success() {
        return Err(Error::Http {
            status: status.as_u16(),
            url: url.to_owned(),
        });
    }
    Ok(response)
}

/// Join a relative path onto a base URL, keeping absolute URLs intact.
pub fn join_url(base: &str, path: &str) -> Result<String> {
    let parsed =
        reqwest::Url::parse(base).map_err(|error| Error::Url(format!("{base}: {error}")))?;
    parsed
        .join(path)
        .map(|url| url.to_string())
        .map_err(|error| Error::Url(format!("{path}: {error}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The service's own docs put the API at `/v1`; a host who types just the
    /// host and port should still reach it.
    #[test]
    fn a_solver_endpoint_gains_its_api_path() {
        let solver = Solver::new("http://192.0.2.1:8191", None).expect("a host and port");
        assert_eq!(solver.endpoint, "http://192.0.2.1:8191/v1");

        let solver = Solver::new("https://solver.example.com/v1", None).expect("a full endpoint");
        assert_eq!(solver.endpoint, "https://solver.example.com/v1");

        assert!(Solver::new("solver.example.com:8191", None).is_err());
        assert!(Solver::new("http://192.0.2.1:8190/", Some("key")).is_ok());
    }

    #[test]
    fn a_solution_carries_its_cookies_and_agent() {
        let solution = serde_json::json!({
            "status": 200,
            "cookies": [
                {"name": "cf_clearance", "value": "abc", "domain": ".example.com"},
                {"name": "__cf_bm", "value": "def", "domain": ".example.com"},
                {"value": "nameless"}
            ],
            "userAgent": "Mozilla/5.0 (X11; Linux x86_64)",
            "response": "<html></html>"
        });
        let pass = solution_pass(&solution).expect("a solved page");
        assert_eq!(
            pass.cookie,
            HeaderValue::from_static("cf_clearance=abc; __cf_bm=def")
        );
        assert_eq!(
            pass.user_agent,
            Some(HeaderValue::from_static("Mozilla/5.0 (X11; Linux x86_64)"))
        );
    }

    #[test]
    fn a_solution_without_cookies_is_no_pass() {
        let solution = serde_json::json!({ "status": 200, "cookies": [], "response": "" });
        assert!(solution_pass(&solution).is_none());
    }
}
