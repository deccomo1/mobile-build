mod md5;
mod services;

use crate::error::{CoreError, Result};
use crate::messages::CoreMessage;
use crate::listener::SecureStorage;
use crate::models::Track;
use crate::rt::{now_s, run, spawn};
use crate::store::JsonFile;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use services::*;
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const SECRETS_KEY: &str = "scrobble";
const CALLBACK_HOST: &str = "scrobble-callback";
const MAX_AGE_S: i64 = 14 * 24 * 3600;
const MAX_BACKOFF_S: u64 = 600;
const CAP_S: u64 = 240;
const MIN_AS_DURATION: i64 = 30;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "lowercase")]
pub enum ScrobbleService {
    LastFm,
    LibreFm,
    Sonosphere,
    ListenBrainz,
    Maloja,
}

impl ScrobbleService {
    const ALL: [ScrobbleService; 5] = [Self::Sonosphere, Self::LastFm, Self::LibreFm, Self::ListenBrainz, Self::Maloja];

    fn id(self) -> &'static str {
        match self {
            Self::LastFm => "lastfm",
            Self::LibreFm => "librefm",
            Self::Sonosphere => "sonosphere",
            Self::ListenBrainz => "listenbrainz",
            Self::Maloja => "maloja",
        }
    }

    fn from_id(s: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|x| x.id() == s)
    }

    fn audioscrobbler(self) -> bool {
        matches!(self, Self::LastFm | Self::LibreFm | Self::Sonosphere)
    }

    fn supports_love(self) -> bool {
        self != Self::Maloja
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ScrobbleAccount {
    pub service: ScrobbleService,
    pub connected: bool,
    pub username: Option<String>,
    pub enabled: bool,
    pub love_on_like: bool,
    pub supports_love: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ScrobbleState {
    pub threshold: u32,
    pub queued: u32,
    pub accounts: Vec<ScrobbleAccount>,
    pub lastfm_custom: bool,
    pub lastfm_api_key: String,
    pub lastfm_api_secret: String,
    pub listenbrainz_token: String,
    pub listenbrainz_url: String,
    pub maloja_url: String,
    pub maloja_key: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
struct ServicePrefs {
    enabled: bool,
    love: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default)]
struct Prefs {
    threshold: u32,
    services: HashMap<ScrobbleService, ServicePrefs>,
    lastfm_custom: bool,
    listenbrainz_url: String,
    listenbrainz_user: Option<String>,
    maloja_url: String,
}

impl Default for Prefs {
    fn default() -> Self {
        Prefs {
            threshold: 75,
            services: HashMap::new(),
            lastfm_custom: false,
            listenbrainz_url: String::new(),
            listenbrainz_user: None,
            maloja_url: String::new(),
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct Session {
    key: String,
    name: String,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(default)]
struct Secrets {
    sessions: HashMap<ScrobbleService, Session>,
    listenbrainz_token: String,
    maloja_key: String,
    lastfm_api_key: String,
    lastfm_api_secret: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Job {
    Scrobble,
    Love,
    Unlove,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Pending {
    id: String,
    service: ScrobbleService,
    job: Job,
    entry: Entry,
    ts: i64,
}

struct Play {
    session: String,
    entry: Entry,
    started: i64,
    listened: Duration,
    since: Option<Instant>,
    announced: bool,
    scrobbled: bool,
}

impl Play {
    fn total(&self) -> Duration {
        self.listened + self.since.map(|s| s.elapsed()).unwrap_or_default()
    }
}

fn threshold_secs(duration_s: Option<i64>, pct: u32) -> u64 {
    match duration_s {
        Some(d) if d > 0 => ((d as u64 * pct.clamp(1, 100) as u64) / 100).clamp(1, CAP_S),
        _ => CAP_S,
    }
}

fn callback_url(service: ScrobbleService) -> String {
    format!("monochrome://{CALLBACK_HOST}/{}", service.id())
}

fn parse_callback(uri: &str) -> Option<(ScrobbleService, Option<String>)> {
    let u = url::Url::parse(uri).ok()?;
    if u.scheme() != "monochrome" || u.host_str() != Some(CALLBACK_HOST) {
        return None;
    }
    let service = ScrobbleService::from_id(u.path().trim_matches('/'))?;
    let token = u.query_pairs().find(|(k, _)| k == "token").map(|(_, v)| v.into_owned()).filter(|s| !s.is_empty());
    Some((service, token))
}

#[uniffi::export]
pub fn scrobble_callback_service(url: String) -> Option<ScrobbleService> {
    parse_callback(&url).map(|(s, _)| s)
}

impl From<SendError> for CoreError {
    fn from(e: SendError) -> Self {
        match e.code {
            Some(code) => CoreError::api(code.clamp(0, u16::MAX as i64) as u16, e.message),
            None => CoreError::msg(e.message),
        }
    }
}

struct AsCreds {
    api: &'static str,
    auth: &'static str,
    key: String,
    secret: String,
    split: bool,
}

#[derive(uniffi::Object)]
pub struct Scrobbler {
    http: reqwest::Client,
    storage: Arc<dyn SecureStorage>,
    prefs: JsonFile<Prefs>,
    queue: JsonFile<Vec<Pending>>,
    secrets: Mutex<Secrets>,
    play: Mutex<Option<Play>>,
    play_gen: AtomicU64,
    pending_auth: Mutex<Option<(ScrobbleService, String)>>,
    mbids: Mutex<HashMap<String, Option<Mbids>>>,
    flushing: AtomicBool,
    again: AtomicBool,
    retry_gen: AtomicU64,
    backoff: Mutex<u64>,
    api_override: Mutex<Option<String>>,
}

impl Scrobbler {
    fn save_secrets(&self, f: impl FnOnce(&mut Secrets)) {
        let json = {
            let mut s = self.secrets.lock().unwrap();
            f(&mut s);
            serde_json::to_string(&*s).ok()
        };
        self.storage.write(SECRETS_KEY.into(), json);
    }

    fn update_service(&self, service: ScrobbleService, f: impl FnOnce(&mut ServicePrefs)) {
        self.prefs.update(|p| {
            f(p.services.entry(service).or_default());
            true
        });
    }

    fn connected(&self, service: ScrobbleService) -> bool {
        let s = self.secrets.lock().unwrap();
        match service {
            ScrobbleService::ListenBrainz => !s.listenbrainz_token.is_empty(),
            ScrobbleService::Maloja => !s.maloja_key.is_empty() && self.prefs.read(|p| !p.maloja_url.trim().is_empty()),
            other => s.sessions.get(&other).is_some_and(|x| !x.key.is_empty()),
        }
    }

    fn service_prefs(&self, service: ScrobbleService) -> ServicePrefs {
        self.prefs.read(|p| p.services.get(&service).cloned().unwrap_or_default())
    }

    fn active(&self, service: ScrobbleService) -> bool {
        self.service_prefs(service).enabled && self.connected(service)
    }

    fn as_creds(&self, service: ScrobbleService) -> Option<AsCreds> {
        match service {
            ScrobbleService::LastFm => {
                let s = self.secrets.lock().unwrap();
                let custom = self.prefs.read(|p| p.lastfm_custom) && !s.lastfm_api_key.trim().is_empty() && !s.lastfm_api_secret.trim().is_empty();
                let (key, secret) = if custom {
                    (s.lastfm_api_key.trim().to_string(), s.lastfm_api_secret.trim().to_string())
                } else {
                    (LASTFM_KEY.to_string(), LASTFM_SECRET.to_string())
                };
                Some(AsCreds { api: LASTFM_API, auth: LASTFM_AUTH, key, secret, split: false })
            }
            ScrobbleService::LibreFm => {
                Some(AsCreds { api: LIBREFM_API, auth: LIBREFM_AUTH, key: LIBREFM_KEY.into(), secret: LIBREFM_SECRET.into(), split: true })
            }
            ScrobbleService::Sonosphere => {
                Some(AsCreds { api: SONOSPHERE_API, auth: SONOSPHERE_AUTH, key: SONOSPHERE_KEY.into(), secret: SONOSPHERE_SECRET.into(), split: true })
            }
            _ => None,
        }
    }

    fn session_key(&self, service: ScrobbleService) -> Option<String> {
        self.secrets.lock().unwrap().sessions.get(&service).map(|s| s.key.clone()).filter(|k| !k.is_empty())
    }

    fn lb_creds(&self) -> (String, String) {
        (lb_base(&self.prefs.read(|p| p.listenbrainz_url.clone())), self.secrets.lock().unwrap().listenbrainz_token.clone())
    }

    async fn mbids_for(&self, base: &str, token: &str, e: &Entry) -> Result<Option<Mbids>, SendError> {
        let key = format!("{}\u{1}{}\u{1}{}", e.primary_artist(), e.track, e.album.clone().unwrap_or_default());
        if let Some(hit) = self.mbids.lock().unwrap().get(&key) {
            return Ok(hit.clone());
        }
        let found = lb_lookup(&self.http, base, token, e).await?;
        self.mbids.lock().unwrap().insert(key, found.clone());
        Ok(found)
    }

    fn api(&self, default: &'static str) -> String {
        self.api_override.lock().unwrap().clone().unwrap_or_else(|| default.to_string())
    }

    async fn now_playing(&self, service: ScrobbleService, e: &Entry) -> Result<(), SendError> {
        if service == ScrobbleService::ListenBrainz {
            let (base, token) = self.lb_creds();
            return lb_post(&self.http, &format!("{base}/1/submit-listens"), &token, &lb_body("playing_now", e, None, None)).await;
        }
        let (Some(c), Some(sk)) = (self.as_creds(service), self.session_key(service)) else { return Ok(()) };
        as_call(&self.http, &self.api(c.api), &signed(&c.key, &c.secret, "track.updateNowPlaying", track_params(e, c.split, None), Some(&sk))).await.map(|_| ())
    }

    async fn send(&self, p: &Pending) -> Result<(), SendError> {
        let gone = || SendError { retry: false, code: None, message: "Not connected".into() };
        match p.service {
            ScrobbleService::ListenBrainz => {
                let (base, token) = self.lb_creds();
                if token.is_empty() {
                    return Err(gone());
                }
                match p.job {
                    Job::Scrobble => {
                        let mbids = self.mbids_for(&base, &token, &p.entry).await.ok().flatten();
                        lb_post(&self.http, &format!("{base}/1/submit-listens"), &token, &lb_body("single", &p.entry, mbids.as_ref(), Some(p.ts))).await
                    }
                    Job::Love | Job::Unlove => {
                        let Some(m) = self.mbids_for(&base, &token, &p.entry).await? else {
                            return Err(SendError { retry: false, code: None, message: "Recording not found".into() });
                        };
                        let score = if p.job == Job::Love { 1 } else { 0 };
                        lb_post(&self.http, &format!("{base}/1/feedback/recording-feedback"), &token, &lb_feedback_body(&m.recording_mbid, score)).await
                    }
                }
            }
            ScrobbleService::Maloja => {
                let base = maloja_base(&self.prefs.read(|p| p.maloja_url.clone()));
                let key = self.secrets.lock().unwrap().maloja_key.clone();
                if base.is_empty() || key.is_empty() || p.job != Job::Scrobble {
                    return Err(gone());
                }
                maloja_submit(&self.http, &base, &maloja_form(&p.entry, &key, Some(p.ts))).await
            }
            service => {
                let (Some(c), Some(sk)) = (self.as_creds(service), self.session_key(service)) else { return Err(gone()) };
                let (method, params) = match p.job {
                    Job::Scrobble => ("track.scrobble", track_params(&p.entry, c.split, Some(p.ts))),
                    Job::Love => ("track.love", love_params(&p.entry, c.split)),
                    Job::Unlove => ("track.unlove", love_params(&p.entry, c.split)),
                };
                as_call(&self.http, &self.api(c.api), &signed(&c.key, &c.secret, method, params, Some(&sk))).await.map(|_| ())
            }
        }
    }

    fn enqueue(&self, items: Vec<Pending>) {
        if items.is_empty() {
            return;
        }
        self.queue.update(|q| {
            q.extend(items);
            true
        });
    }

    fn pending(service: ScrobbleService, job: Job, entry: &Entry, ts: i64) -> Pending {
        Pending { id: uuid::Uuid::new_v4().to_string(), service, job, entry: entry.clone(), ts }
    }

    fn kick(self: &Arc<Self>) {
        let this = self.clone();
        spawn(async move { this.flush_inner().await });
    }

    async fn flush_pass(&self) -> HashSet<ScrobbleService> {
        let items = self.queue.read(|q| q.clone());
        let now = now_s();
        let mut done: HashSet<String> = HashSet::new();
        let mut blocked: HashSet<ScrobbleService> = HashSet::new();
        for p in &items {
            if blocked.contains(&p.service) {
                continue;
            }
            if now - p.ts > MAX_AGE_S || !self.connected(p.service) {
                done.insert(p.id.clone());
                continue;
            }
            if !self.service_prefs(p.service).enabled {
                continue;
            }
            match self.send(p).await {
                Err(e) if e.retry => {
                    blocked.insert(p.service);
                }
                _ => {
                    done.insert(p.id.clone());
                }
            }
        }
        if !done.is_empty() {
            self.queue.update(|q| {
                q.retain(|p| !done.contains(&p.id));
                true
            });
        }
        blocked
    }

    async fn flush_inner(self: Arc<Self>) {
        let blocked = loop {
            if self.flushing.swap(true, Ordering::SeqCst) {
                self.again.store(true, Ordering::SeqCst);
                return;
            }
            self.again.store(false, Ordering::SeqCst);
            let blocked = self.flush_pass().await;
            self.flushing.store(false, Ordering::SeqCst);
            if !self.again.load(Ordering::SeqCst) {
                break blocked;
            }
        };
        let gen = self.retry_gen.fetch_add(1, Ordering::SeqCst) + 1;
        if blocked.is_empty() {
            *self.backoff.lock().unwrap() = 0;
            return;
        }
        let wait = {
            let mut b = self.backoff.lock().unwrap();
            *b = if *b == 0 { 60 } else { (*b * 2).min(MAX_BACKOFF_S) };
            *b
        };
        let this = self.clone();
        spawn(async move {
            tokio::time::sleep(Duration::from_secs(wait)).await;
            if this.retry_gen.load(Ordering::SeqCst) == gen {
                this.kick();
            }
        });
    }

    fn check_play(self: &Arc<Self>) {
        let pct = self.prefs.read(|p| p.threshold);
        let due = {
            let mut guard = self.play.lock().unwrap();
            let Some(play) = guard.as_mut() else { return };
            if play.scrobbled || play.total().as_secs() < threshold_secs(play.entry.duration, pct) {
                return;
            }
            play.scrobbled = true;
            (play.entry.clone(), play.started)
        };
        let (entry, ts) = due;
        let items = ScrobbleService::ALL
            .into_iter()
            .filter(|s| self.active(*s))
            .filter(|s| !(s.audioscrobbler() && entry.duration.is_some_and(|d| d < MIN_AS_DURATION)))
            .map(|s| Self::pending(s, Job::Scrobble, &entry, ts))
            .collect::<Vec<_>>();
        if !items.is_empty() {
            self.enqueue(items);
            self.kick();
        }
    }

    fn schedule_play(self: &Arc<Self>) {
        let gen = self.play_gen.fetch_add(1, Ordering::SeqCst) + 1;
        let pct = self.prefs.read(|p| p.threshold);
        let remaining = {
            let guard = self.play.lock().unwrap();
            let Some(play) = guard.as_ref() else { return };
            if play.scrobbled || play.since.is_none() {
                return;
            }
            Duration::from_secs(threshold_secs(play.entry.duration, pct)).saturating_sub(play.total())
        };
        let this = self.clone();
        spawn(async move {
            tokio::time::sleep(remaining + Duration::from_millis(250)).await;
            if this.play_gen.load(Ordering::SeqCst) == gen {
                this.check_play();
            }
        });
    }

    fn announce(self: &Arc<Self>, entry: Entry) {
        let services: Vec<ScrobbleService> = ScrobbleService::ALL.into_iter().filter(|s| *s != ScrobbleService::Maloja && self.active(*s)).collect();
        if services.is_empty() {
            return;
        }
        let this = self.clone();
        spawn(async move {
            for s in services {
                let _ = this.now_playing(s, &entry).await;
            }
        });
    }

    fn connect_session(&self, service: ScrobbleService, v: &Value) -> Result<String> {
        let session = v.get("session").ok_or_else(|| CoreError::Malformed("Malformed response".into()))?;
        let key = session.get("key").and_then(Value::as_str).unwrap_or_default().to_string();
        if key.is_empty() {
            return Err(CoreError::Malformed("Malformed response".into()));
        }
        let name = session.get("name").and_then(Value::as_str).unwrap_or_default().to_string();
        self.save_secrets(|s| {
            s.sessions.insert(service, Session { key, name: name.clone() });
        });
        self.update_service(service, |p| p.enabled = true);
        Ok(name)
    }

    fn require_as(&self, service: ScrobbleService) -> Result<AsCreds> {
        self.as_creds(service).ok_or_else(|| CoreError::Internal("Unsupported service".into()))
    }
}

#[uniffi::export]
impl Scrobbler {
    #[uniffi::constructor]
    pub fn new(data_dir: String, user_agent: String, storage: Arc<dyn SecureStorage>) -> Arc<Self> {
        let dir = PathBuf::from(data_dir);
        let http = reqwest::Client::builder()
            .user_agent(user_agent)
            .connect_timeout(Duration::from_secs(15))
            .read_timeout(Duration::from_secs(30))
            .build()
            .expect("http client");
        let secrets = storage.read(SECRETS_KEY.into()).and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default();
        let this = Arc::new(Scrobbler {
            http,
            storage,
            prefs: JsonFile::load(dir.join("scrobble.json")),
            queue: JsonFile::load(dir.join("scrobble-queue.json")),
            secrets: Mutex::new(secrets),
            play: Mutex::new(None),
            play_gen: AtomicU64::new(0),
            pending_auth: Mutex::new(None),
            mbids: Mutex::new(HashMap::new()),
            flushing: AtomicBool::new(false),
            again: AtomicBool::new(false),
            retry_gen: AtomicU64::new(0),
            backoff: Mutex::new(0),
            api_override: Mutex::new(None),
        });
        this.kick();
        this
    }

    pub fn state(&self) -> ScrobbleState {
        let prefs = self.prefs.read(|p| p.clone());
        let secrets = self.secrets.lock().unwrap().clone();
        let accounts = ScrobbleService::ALL
            .into_iter()
            .map(|service| {
                let sp = prefs.services.get(&service).cloned().unwrap_or_default();
                let username = match service {
                    ScrobbleService::ListenBrainz => prefs.listenbrainz_user.clone(),
                    ScrobbleService::Maloja => None,
                    other => secrets.sessions.get(&other).map(|s| s.name.clone()).filter(|n| !n.is_empty()),
                };
                ScrobbleAccount {
                    service,
                    connected: self.connected(service),
                    username,
                    enabled: sp.enabled,
                    love_on_like: sp.love,
                    supports_love: service.supports_love(),
                }
            })
            .collect();
        ScrobbleState {
            threshold: prefs.threshold.clamp(1, 100),
            queued: self.queue.read(|q| q.len() as u32),
            accounts,
            lastfm_custom: prefs.lastfm_custom,
            lastfm_api_key: secrets.lastfm_api_key,
            lastfm_api_secret: secrets.lastfm_api_secret,
            listenbrainz_token: secrets.listenbrainz_token,
            listenbrainz_url: prefs.listenbrainz_url,
            maloja_url: prefs.maloja_url,
            maloja_key: secrets.maloja_key,
        }
    }

    pub fn set_enabled(self: Arc<Self>, service: ScrobbleService, enabled: bool) {
        self.update_service(service, |p| p.enabled = enabled);
        if enabled {
            self.kick();
        }
    }

    pub fn set_love_on_like(&self, service: ScrobbleService, love: bool) {
        self.update_service(service, |p| p.love = love);
    }

    pub fn set_threshold(self: Arc<Self>, percent: u32) {
        self.prefs.update(|p| {
            p.threshold = percent.clamp(1, 100);
            true
        });
        self.schedule_play();
    }

    pub fn set_lastfm_credentials(&self, custom: bool, api_key: String, api_secret: String) {
        let before = self.as_creds(ScrobbleService::LastFm).map(|c| c.key);
        self.prefs.update(|p| {
            p.lastfm_custom = custom;
            true
        });
        self.save_secrets(|s| {
            s.lastfm_api_key = api_key.trim().to_string();
            s.lastfm_api_secret = api_secret.trim().to_string();
        });
        if self.as_creds(ScrobbleService::LastFm).map(|c| c.key) != before {
            self.disconnect(ScrobbleService::LastFm);
        }
    }

    pub async fn begin_auth(self: Arc<Self>, service: ScrobbleService) -> Result<String> {
        run(async move {
            let c = self.require_as(service)?;
            let v = as_call(&self.http, &self.api(c.api), &signed(&c.key, &c.secret, "auth.getToken", vec![], None)).await?;
            let token =
                v.get("token").and_then(Value::as_str).filter(|t| !t.is_empty()).ok_or_else(|| CoreError::Malformed("Malformed response".into()))?.to_string();
            *self.pending_auth.lock().unwrap() = Some((service, token.clone()));
            let q = form(&[("api_key".into(), c.key.clone()), ("token".into(), token), ("cb".into(), callback_url(service))]);
            Ok(format!("{}?{q}", c.auth))
        })
        .await
    }

    pub fn pending_auth(&self) -> Option<ScrobbleService> {
        self.pending_auth.lock().unwrap().as_ref().map(|(s, _)| *s)
    }

    pub fn cancel_auth(&self) {
        *self.pending_auth.lock().unwrap() = None;
    }

    pub async fn complete_auth(self: Arc<Self>, service: ScrobbleService, callback: Option<String>) -> Result<String> {
        run(async move {
            let from_cb = callback.as_deref().and_then(parse_callback).filter(|(s, _)| *s == service).and_then(|(_, t)| t);
            let pending = self.pending_auth.lock().unwrap().clone().filter(|(s, _)| *s == service).map(|(_, t)| t);
            let token = from_cb.or(pending).ok_or_else(|| CoreError::msg(CoreMessage::ScrobbleAuthIncomplete))?;
            let c = self.require_as(service)?;
            let v = as_call(&self.http, &self.api(c.api), &signed(&c.key, &c.secret, "auth.getSession", vec![("token".into(), token)], None)).await?;
            let name = self.connect_session(service, &v)?;
            *self.pending_auth.lock().unwrap() = None;
            self.kick();
            Ok(name)
        })
        .await
    }

    pub async fn login_lastfm(self: Arc<Self>, username: String, password: String) -> Result<String> {
        run(async move {
            let c = self.require_as(ScrobbleService::LastFm)?;
            let params = vec![("username".to_string(), username.trim().to_string()), ("password".to_string(), password)];
            let v = as_call(&self.http, &self.api(c.api), &signed(&c.key, &c.secret, "auth.getMobileSession", params, None)).await?;
            let name = self.connect_session(ScrobbleService::LastFm, &v)?;
            self.kick();
            Ok(name)
        })
        .await
    }

    pub async fn set_listenbrainz(self: Arc<Self>, token: String, url: String) -> Result<Option<String>> {
        run(async move {
            let token = token.trim().to_string();
            let url = url.trim().to_string();
            if token.is_empty() {
                self.disconnect(ScrobbleService::ListenBrainz);
                self.prefs.update(|p| {
                    p.listenbrainz_url = url;
                    true
                });
                return Ok(None);
            }
            let user = match lb_validate(&self.http, &lb_base(&url), &token).await {
                Ok(u) => u,
                Err(e) if e.retry && e.code.is_none() => None,
                Err(e) => return Err(e.into()),
            };
            let was = self.connected(ScrobbleService::ListenBrainz);
            self.save_secrets(|s| s.listenbrainz_token = token);
            self.prefs.update(|p| {
                p.listenbrainz_url = url;
                if user.is_some() {
                    p.listenbrainz_user = user.clone();
                }
                let sp = p.services.entry(ScrobbleService::ListenBrainz).or_default();
                if !was {
                    sp.enabled = true;
                }
                true
            });
            self.mbids.lock().unwrap().clear();
            self.kick();
            Ok(user)
        })
        .await
    }

    pub fn set_maloja(self: Arc<Self>, url: String, api_key: String) {
        let was = self.connected(ScrobbleService::Maloja);
        self.prefs.update(|p| {
            p.maloja_url = url.trim().to_string();
            true
        });
        self.save_secrets(|s| s.maloja_key = api_key.trim().to_string());
        if !was && self.connected(ScrobbleService::Maloja) {
            self.update_service(ScrobbleService::Maloja, |p| p.enabled = true);
        }
        self.kick();
    }

    pub fn disconnect(&self, service: ScrobbleService) {
        self.save_secrets(|s| match service {
            ScrobbleService::ListenBrainz => s.listenbrainz_token.clear(),
            ScrobbleService::Maloja => s.maloja_key.clear(),
            other => {
                s.sessions.remove(&other);
            }
        });
        self.prefs.update(|p| {
            if service == ScrobbleService::ListenBrainz {
                p.listenbrainz_user = None;
            }
            p.services.entry(service).or_default().enabled = false;
            true
        });
        self.queue.update(|q| {
            let n = q.len();
            q.retain(|p| p.service != service);
            q.len() != n
        });
    }

    pub fn playback(self: Arc<Self>, track: Option<Track>, session: String, playing: bool) {
        let Some(track) = track.filter(|t| !crate::podcasts::is_episode_id(&t.id)) else {
            self.play_gen.fetch_add(1, Ordering::SeqCst);
            if let Some(p) = self.play.lock().unwrap().as_mut() {
                p.listened = p.total();
                p.since = None;
            }
            return;
        };
        let announce = {
            let mut guard = self.play.lock().unwrap();
            if guard.as_ref().is_none_or(|p| p.session != session) {
                *guard = Some(Play {
                    session,
                    entry: Entry::from_track(&track),
                    started: now_s(),
                    listened: Duration::ZERO,
                    since: None,
                    announced: false,
                    scrobbled: false,
                });
            }
            let play = guard.as_mut().unwrap();
            match (playing, play.since) {
                (true, None) => play.since = Some(Instant::now()),
                (false, Some(_)) => {
                    play.listened = play.total();
                    play.since = None;
                }
                _ => {}
            }
            if playing && !play.announced {
                play.announced = true;
                if play.listened.is_zero() {
                    play.started = now_s();
                }
                Some(play.entry.clone())
            } else {
                None
            }
        };
        if let Some(e) = announce {
            self.announce(e);
        }
        self.check_play();
        self.schedule_play();
    }

    pub fn love(self: Arc<Self>, track: Track, loved: bool) {
        let entry = Entry::from_track(&track);
        let job = if loved { Job::Love } else { Job::Unlove };
        let items: Vec<Pending> = ScrobbleService::ALL
            .into_iter()
            .filter(|s| s.supports_love() && self.service_prefs(*s).love && self.active(*s))
            .map(|s| Self::pending(s, job, &entry, now_s()))
            .collect();
        if !items.is_empty() {
            self.enqueue(items);
            self.kick();
        }
    }

    pub fn flush(self: Arc<Self>) {
        *self.backoff.lock().unwrap() = 0;
        self.kick();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn threshold_matches_web() {
        assert_eq!(threshold_secs(Some(200), 75), 150);
        assert_eq!(threshold_secs(Some(600), 75), 240);
        assert_eq!(threshold_secs(Some(100), 0), 1);
        assert_eq!(threshold_secs(Some(100), 500), 100);
        assert_eq!(threshold_secs(None, 75), 240);
        assert_eq!(threshold_secs(Some(0), 75), 240);
    }

    #[test]
    fn parses_callbacks() {
        assert_eq!(callback_url(ScrobbleService::LastFm), "monochrome://scrobble-callback/lastfm");
        assert_eq!(parse_callback("monochrome://scrobble-callback/lastfm?token=abc"), Some((ScrobbleService::LastFm, Some("abc".into()))));
        assert_eq!(parse_callback("monochrome://scrobble-callback/sonosphere"), Some((ScrobbleService::Sonosphere, None)));
        assert_eq!(parse_callback("monochrome://auth-callback?token=abc"), None);
        assert_eq!(parse_callback("https://scrobble-callback/lastfm"), None);
        assert_eq!(scrobble_callback_service("monochrome://scrobble-callback/librefm/?token=x".into()), Some(ScrobbleService::LibreFm));
    }

    #[test]
    fn prefs_and_queue_roundtrip() {
        let mut p = Prefs::default();
        p.services.insert(ScrobbleService::ListenBrainz, ServicePrefs { enabled: true, love: true });
        let json = serde_json::to_string(&p).unwrap();
        assert!(json.contains("\"listenbrainz\""));
        let back: Prefs = serde_json::from_str(&json).unwrap();
        assert!(back.services[&ScrobbleService::ListenBrainz].love);
        assert_eq!(serde_json::from_str::<Prefs>("{}").unwrap().threshold, 75);
        let entry = Entry { artist: "A".into(), track: "T".into(), album: None, duration: Some(100), track_number: None, isrc: None };
        let q = vec![Scrobbler::pending(ScrobbleService::Maloja, Job::Scrobble, &entry, 5)];
        let back: Vec<Pending> = serde_json::from_str(&serde_json::to_string(&q).unwrap()).unwrap();
        assert_eq!(back[0].service, ScrobbleService::Maloja);
        assert_eq!(back[0].job, Job::Scrobble);
        assert_eq!(back[0].entry, entry);
        // Older queue files carried an `attempts` counter; unknown fields must still load.
        let legacy = r#"[{"id":"x","service":"lastfm","job":"scrobble","entry":{"artist":"A","track":"T"},"ts":5,"attempts":3}]"#;
        let legacy: Vec<Pending> = serde_json::from_str(legacy).unwrap();
        assert_eq!(legacy[0].service, ScrobbleService::LastFm);
        assert_eq!(legacy[0].ts, 5);
    }

    #[derive(Default)]
    struct MemStorage(Mutex<HashMap<String, String>>);

    impl SecureStorage for MemStorage {
        fn read(&self, key: String) -> Option<String> {
            self.0.lock().unwrap().get(&key).cloned()
        }

        fn write(&self, key: String, value: Option<String>) {
            let mut s = self.0.lock().unwrap();
            match value {
                Some(v) => {
                    s.insert(key, v);
                }
                None => {
                    s.remove(&key);
                }
            }
        }
    }

    fn temp_dir() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("mono-scrobble-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn lastfm_scrobbler(dir: &std::path::Path) -> Arc<Scrobbler> {
        std::fs::write(dir.join("scrobble.json"), r#"{"threshold":75,"services":{"lastfm":{"enabled":true,"love":false}}}"#).unwrap();
        let storage = Arc::new(MemStorage::default());
        storage.write("scrobble".into(), Some(r#"{"sessions":{"lastfm":{"key":"sk","name":"alice"}}}"#.into()));
        Scrobbler::new(dir.to_string_lossy().into_owned(), "test".into(), storage)
    }

    fn local_track() -> Track {
        Track {
            id: "desktop-local".into(),
            title: "Offline Song".into(),
            artists: vec![crate::models::ArtistRef { id: "a".into(), name: "Test Artist".into() }],
            album_id: None,
            album_title: Some("Local Album".into()),
            artwork: None,
            duration_ms: 100_000,
            explicit: false,
            track_number: Some(1),
            disc_number: None,
            playable: true,
            isrc: None,
            release_date: None,
        }
    }

    fn scrobble_server(reply: impl Fn(&str) -> (u16, String) + Send + 'static) -> (String, Arc<Mutex<Vec<String>>>) {
        use std::io::{BufRead, BufReader, Read, Write};
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let root = format!("http://{}", listener.local_addr().unwrap());
        let seen = Arc::new(Mutex::new(vec![]));
        let log = seen.clone();
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                if reader.read_line(&mut line).is_err() {
                    continue;
                }
                let mut len = 0usize;
                loop {
                    line.clear();
                    if reader.read_line(&mut line).unwrap_or(0) == 0 {
                        break;
                    }
                    if line == "\r\n" || line == "\n" {
                        break;
                    }
                    let lower = line.to_ascii_lowercase();
                    if let Some(v) = lower.strip_prefix("content-length:") {
                        len = v.trim().parse().unwrap_or(0);
                    }
                }
                let mut body = vec![0u8; len];
                let _ = reader.read_exact(&mut body);
                let body = String::from_utf8_lossy(&body).into_owned();
                log.lock().unwrap().push(body.clone());
                let (code, resp) = reply(&body);
                let mut out = reader.into_inner();
                let _ = write!(out, "HTTP/1.1 {code} OK\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{resp}", resp.len());
            }
        });
        (root, seen)
    }

    #[test]
    fn offline_play_is_scrobbled_when_online_again() {
        let dir = temp_dir();
        let s = lastfm_scrobbler(&dir);
        s.clone().set_threshold(1);
        *s.api_override.lock().unwrap() = Some("http://127.0.0.1:1/2.0/".into());
        let started = now_s();
        s.clone().playback(Some(local_track()), "session-1".into(), true);
        let deadline = Instant::now() + Duration::from_secs(5);
        while s.state().queued != 1 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(s.state().queued, 1, "offline play should stay queued");
        std::thread::sleep(Duration::from_millis(300));
        assert_eq!(s.state().queued, 1, "a failed network send must not discard the scrobble");
        let queued_json = std::fs::read_to_string(dir.join("scrobble-queue.json")).unwrap_or_default();
        assert!(queued_json.contains("Offline Song"), "pending scrobble should be persisted: {queued_json}");

        let (root, seen) = scrobble_server(|body| {
            if body.contains("method=track.scrobble") {
                (200, r#"{"scrobbles":{"@attr":{"accepted":1,"ignored":0}}}"#.into())
            } else {
                (200, "{}".into())
            }
        });
        *s.api_override.lock().unwrap() = Some(format!("{root}/2.0/"));
        s.clone().flush();
        let deadline = Instant::now() + Duration::from_secs(5);
        while s.state().queued != 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(s.state().queued, 0, "queued scrobble should flush once online");
        let sent = seen.lock().unwrap().clone();
        let scrobble = sent.iter().find(|b| b.contains("method=track.scrobble")).expect("scrobble request");
        assert!(scrobble.contains("artist=Test+Artist"), "body: {scrobble}");
        assert!(scrobble.contains("track=Offline+Song"), "body: {scrobble}");
        assert!(scrobble.contains("album=Local+Album"), "body: {scrobble}");
        assert!(scrobble.contains("sk=sk"), "body: {scrobble}");
        let ts: i64 = scrobble
            .split('&')
            .find_map(|p| p.strip_prefix("timestamp="))
            .expect("timestamp")
            .parse()
            .expect("numeric timestamp");
        assert!((started - ts).abs() <= 2, "scrobble should keep the original play time: {started} vs {ts}");
    }

    #[test]
    fn disabled_service_keeps_queue_until_reenabled() {
        let dir = temp_dir();
        let s = lastfm_scrobbler(&dir);
        s.clone().set_enabled(ScrobbleService::LastFm, false);
        let (root, seen) = scrobble_server(|body| {
            assert!(body.contains("method=track.scrobble"));
            (200, r#"{"scrobbles":{"@attr":{"accepted":1,"ignored":0}}}"#.into())
        });
        *s.api_override.lock().unwrap() = Some(format!("{root}/2.0/"));
        let entry = Entry::from_track(&local_track());
        s.enqueue(vec![Scrobbler::pending(ScrobbleService::LastFm, Job::Scrobble, &entry, now_s())]);
        crate::rt::rt().block_on(s.flush_pass());
        assert_eq!(s.state().queued, 1);
        assert!(seen.lock().unwrap().is_empty());
        s.clone().set_enabled(ScrobbleService::LastFm, true);
        let deadline = Instant::now() + Duration::from_secs(5);
        while s.state().queued != 0 && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(s.state().queued, 0);
        assert_eq!(seen.lock().unwrap().len(), 1);
    }
}
