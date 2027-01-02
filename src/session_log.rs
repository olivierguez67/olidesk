//! Log of the sessions this admin device makes, for olidesk-api's /api/sessions.
//!
//! Kept here rather than in the UI because windows come and go independently of the
//! connections. The UI sends it (flutter/lib/common/olidesk_session_log.dart): each change
//! raises `EVENT`, and what the server hasn't confirmed is saved, so that going offline or
//! crashing loses at most the last minute.

use crate::client::LoginConfigHandler;
use hbb_common::{
    config::LocalConfig, lazy_static, log, rendezvous_proto::ConnType, serde_json, uuid::Uuid,
};
use serde_derive::{Deserialize, Serialize};
use std::{
    sync::{Arc, Mutex, RwLock},
    time::Duration,
};

const EVENT: &str = "olidesk_session_log";
const KEY_UNSENT: &str = "olidesk-session-log";
// Only devices that have joined the address book keep a log.
const KEY_TOKEN: &str = "olidesk-ab-token";
const TICK: Duration = Duration::from_secs(60);
// Ticks between progress reports to the server.
const REPORT_TICKS: u32 = 5;
// Without a tick for this long the device was asleep, which isn't connected time.
const MAX_GAP_SECS: i64 = 150;
const MAX_UNSENT: usize = 2000;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct Entry {
    uuid: String,
    olidesk_id: String,
    conn_type: String,
    // Unix time, in seconds.
    started_at: i64,
    ended_at: i64,
    connected_secs: i64,
    #[serde(skip)]
    session_id: u64,
    // Connections open now. More than one only for port forwards.
    #[serde(skip)]
    active: u32,
    #[serde(skip)]
    last_tick: i64,
    #[serde(skip)]
    sent: bool,
}

impl Entry {
    fn advance(&mut self, now: i64) {
        if self.active == 0 {
            return;
        }
        let elapsed = now - self.last_tick;
        self.last_tick = now;
        if (1..=MAX_GAP_SECS).contains(&elapsed) {
            self.connected_secs += elapsed;
            self.ended_at = now;
            self.sent = false;
        }
    }
}

#[derive(Default)]
struct Log {
    entries: Vec<Entry>,
    ticking: bool,
}

impl Log {
    fn find(&mut self, session_id: u64, conn_type: &str) -> Option<&mut Entry> {
        self.entries
            .iter_mut()
            .find(|e| e.session_id == session_id && e.conn_type == conn_type)
    }

    /// A reconnect continues the entry of the same session.
    fn connected(&mut self, session_id: u64, id: &str, conn_type: &str, now: i64) {
        if self.find(session_id, conn_type).is_none() {
            self.entries.push(Entry {
                uuid: Uuid::new_v4().to_string(),
                olidesk_id: id.to_owned(),
                conn_type: conn_type.to_owned(),
                started_at: now,
                ended_at: now,
                session_id,
                ..Default::default()
            });
        }
        if let Some(e) = self.find(session_id, conn_type) {
            e.advance(now);
            if e.active == 0 {
                e.last_tick = now;
            }
            e.active += 1;
        }
    }

    fn disconnected(&mut self, session_id: u64, conn_type: &str, now: i64) -> bool {
        match self.find(session_id, conn_type) {
            Some(e) if e.active > 0 => {
                e.advance(now);
                e.active -= 1;
                true
            }
            _ => false,
        }
    }

    fn tick(&mut self, now: i64) -> bool {
        self.entries.iter_mut().for_each(|e| e.advance(now));
        self.entries.iter().any(|e| e.active > 0)
    }

    /// Ages rather than times, because devices' clocks may disagree.
    fn unsent(&self, now: i64) -> serde_json::Value {
        self.entries
            .iter()
            .filter(|e| !e.sent)
            .take(200)
            .map(|e| {
                serde_json::json!({
                    "uuid": e.uuid,
                    "olidesk_id": e.olidesk_id,
                    "conn_type": e.conn_type,
                    "started_seconds_ago": (now - e.started_at).max(0),
                    "ended_seconds_ago": (now - e.ended_at).max(0),
                    "connected_seconds": e.connected_secs,
                })
            })
            .collect()
    }

    /// `sent` is what `unsent` returned. Entries that changed since stay unsent.
    fn mark_sent(&mut self, sent: &str) {
        let sent: Vec<serde_json::Value> = serde_json::from_str(sent).unwrap_or_default();
        for s in sent {
            if let Some(e) = self.entries.iter_mut().find(|e| s["uuid"] == e.uuid) {
                e.sent = s["connected_seconds"] == e.connected_secs;
            }
        }
    }

    fn save(&mut self) {
        let unsent: Vec<&Entry> = self.entries.iter().filter(|e| !e.sent).collect();
        let skip = unsent.len().saturating_sub(MAX_UNSENT);
        let value = if unsent.is_empty() {
            "".to_owned()
        } else {
            serde_json::to_string(&unsent[skip..]).unwrap_or_default()
        };
        LocalConfig::set_option(KEY_UNSENT.to_owned(), value);
    }
}

lazy_static::lazy_static! {
    static ref LOG: Mutex<Log> = Mutex::new(Log {
        entries: serde_json::from_str(&LocalConfig::get_option(KEY_UNSENT)).unwrap_or_default(),
        ticking: false,
    });
}

fn now() -> i64 {
    hbb_common::get_time() / 1000
}

fn notify() {
    crate::flutter::push_global_event(
        crate::flutter::APP_TYPE_MAIN,
        serde_json::json!({ "name": EVENT }).to_string(),
    );
}

fn tick_while_connected() {
    let mut ticks = 0;
    loop {
        std::thread::sleep(TICK);
        {
            let mut log = LOG.lock().unwrap();
            let connected = log.tick(now());
            log.save();
            if !connected {
                log.ticking = false;
                return;
            }
        }
        ticks += 1;
        if ticks % REPORT_TICKS == 0 {
            notify();
        }
    }
}

/// A connection that has logged in, until dropped.
pub struct Connection {
    session_id: u64,
    conn_type: &'static str,
}

impl Connection {
    pub fn new(lc: &Arc<RwLock<LoginConfigHandler>>) -> Option<Self> {
        if LocalConfig::get_option(KEY_TOKEN).is_empty() {
            return None;
        }
        let (session_id, id, conn_type) = {
            let lc = lc.read().unwrap();
            (lc.session_id, lc.get_id().to_owned(), lc.conn_type)
        };
        let conn_type = match conn_type {
            ConnType::FILE_TRANSFER => "file-transfer",
            ConnType::VIEW_CAMERA => "view-camera",
            ConnType::TERMINAL => "terminal",
            ConnType::PORT_FORWARD => "port-forward",
            ConnType::RDP => "rdp",
            _ => "remote",
        };
        {
            let mut log = LOG.lock().unwrap();
            log.connected(session_id, &id, conn_type, now());
            log.save();
            if !log.ticking {
                log.ticking = true;
                std::thread::spawn(tick_while_connected);
            }
        }
        notify();
        Some(Self {
            session_id,
            conn_type,
        })
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        {
            let mut log = LOG.lock().unwrap();
            if !log.disconnected(self.session_id, self.conn_type, now()) {
                log::error!("session log: {} was not connected", self.session_id);
            }
            log.save();
        }
        notify();
    }
}

pub fn unsent() -> String {
    LOG.lock().unwrap().unsent(now()).to_string()
}

pub fn mark_sent(sent: &str) {
    let mut log = LOG.lock().unwrap();
    log.mark_sent(sent);
    log.save();
}

#[cfg(test)]
mod tests {
    use super::*;

    fn secs(log: &Log) -> (i64, i64) {
        (log.entries[0].ended_at, log.entries[0].connected_secs)
    }

    #[test]
    fn test_reconnect_continues_without_the_gap() {
        let mut log = Log::default();
        log.connected(1, "9", "remote", 1000);
        assert!(log.tick(1060));
        assert!(log.disconnected(1, "remote", 1090));
        assert!(!log.tick(1120));
        assert_eq!(secs(&log), (1090, 90));
        log.connected(1, "9", "remote", 5000);
        log.disconnected(1, "remote", 5010);
        assert_eq!((log.entries.len(), secs(&log)), (1, (5010, 100)));
        // Same session ID, as when opened from a remote window.
        log.connected(1, "9", "file-transfer", 5020);
        assert_eq!(log.entries.len(), 2);
        assert!(!log.disconnected(1, "remote", 5030));
    }

    #[test]
    fn test_sleep_is_not_connected_time() {
        let mut log = Log::default();
        log.connected(1, "9", "remote", 1000);
        log.tick(1060);
        log.tick(40000);
        log.disconnected(1, "remote", 40000);
        assert_eq!(secs(&log), (1060, 60));
        // Nor is the clock being set back.
        log.connected(1, "9", "remote", 41000);
        log.disconnected(1, "remote", 30000);
        assert_eq!(secs(&log), (1060, 60));
    }

    #[test]
    fn test_overlapping_port_forwards_count_once() {
        let mut log = Log::default();
        log.connected(1, "9", "rdp", 1000);
        log.connected(1, "9", "rdp", 1010);
        log.disconnected(1, "rdp", 1020);
        log.disconnected(1, "rdp", 1030);
        assert_eq!(secs(&log), (1030, 30));
    }

    #[test]
    fn test_only_unchanged_entries_are_marked_sent() {
        let mut log = Log::default();
        log.connected(1, "9", "remote", 1000);
        let sent = log.unsent(1005).to_string();
        log.mark_sent(&sent);
        assert_eq!(log.unsent(1005), serde_json::json!([]));
        log.tick(1060);
        log.mark_sent(&sent);
        let unsent = log.unsent(1070);
        assert_eq!(unsent[0]["started_seconds_ago"], 70);
        assert_eq!(unsent[0]["ended_seconds_ago"], 10);
        assert_eq!(unsent[0]["connected_seconds"], 60);
    }
}
