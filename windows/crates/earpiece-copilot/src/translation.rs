use crate::{LlmClient, LlmSettings, LlmTransport};
use parking_lot::Mutex;
use std::{
    collections::{HashMap, VecDeque},
    sync::Arc,
};
use tokio::sync::{watch, OnceCell};

type Pending = Arc<OnceCell<Option<String>>>;
#[derive(Default)]
struct Cache {
    entries: VecDeque<(String, String)>,
    pending: HashMap<String, Pending>,
}
impl Cache {
    fn get(&mut self, key: &str) -> Option<String> {
        let i = self.entries.iter().position(|(k, _)| k == key)?;
        let item = self.entries.remove(i)?;
        let value = item.1.clone();
        self.entries.push_back(item);
        Some(value)
    }
    fn insert(&mut self, key: String, value: String) {
        self.entries.push_back((key, value));
        if self.entries.len() > 256 {
            self.entries.pop_front();
        }
    }
}
pub struct LiveTranslationService {
    transport: Arc<dyn LlmTransport>,
    cache: Mutex<Cache>,
    reset: watch::Sender<()>,
}

// If the caller drops the future, a remaining waiter can resume initialization.
// The last waiter also removes failed or abandoned requests.
struct Waiter<'a> {
    cache: &'a Mutex<Cache>,
    key: &'a str,
    cell: Pending,
}
impl Drop for Waiter<'_> {
    fn drop(&mut self) {
        let mut cache = self.cache.lock();
        if Arc::strong_count(&self.cell) == 2
            && cache
                .pending
                .get(self.key)
                .is_some_and(|p| Arc::ptr_eq(p, &self.cell))
        {
            cache.pending.remove(self.key);
        }
    }
}
impl LiveTranslationService {
    pub fn new(transport: Arc<dyn LlmTransport>) -> Self {
        Self {
            transport,
            cache: Mutex::default(),
            reset: watch::channel(()).0,
        }
    }
    pub fn needs_chinese_translation(text: &str) -> bool {
        let (mut han, mut latin, mut words, mut in_word) = (0, 0, 0, false);
        for c in text.chars() {
            if c.is_ascii_alphabetic() {
                if !in_word {
                    words += 1
                }
                latin += 1;
                in_word = true;
            } else {
                in_word = false;
                if ('\u{3400}'..='\u{9fff}').contains(&c) {
                    han += 1
                }
            }
        }
        if han == 0 {
            latin >= 3 || (latin >= 2 && text.contains('?'))
        } else {
            words >= 3 && latin >= 8 && latin >= han * 2
        }
    }
    pub fn cached_translation(&self, text: &str) -> Option<String> {
        self.cache.lock().get(text.trim())
    }
    pub fn clear_cache(&self) {
        let mut cache = self.cache.lock();
        self.reset.send_replace(());
        *cache = Cache::default();
    }
    /// Capture before queuing a translation, to guard the interval before the
    /// task starts and the interval between completion and committing its text.
    pub fn subscribe_resets(&self) -> watch::Receiver<()> {
        self.reset.subscribe()
    }
    #[allow(clippy::too_many_arguments)]
    pub async fn translate_if_needed(
        &self,
        text: &str,
        glossary: &[String],
        recent_context: Option<&str>,
        settings: &LlmSettings,
        api_key: Option<&str>,
        force: bool,
        mut on_partial: Option<&mut (dyn FnMut(&str) + Send)>,
    ) -> Option<String> {
        let key = text.trim();
        if key.is_empty() || (!force && !Self::needs_chinese_translation(key)) {
            return None;
        }
        let (waiter, mut reset) = {
            let mut cache = self.cache.lock();
            if let Some(value) = cache.get(key) {
                drop(cache);
                if let Some(cb) = on_partial {
                    cb(&value)
                }
                return Some(value);
            }
            let cell = cache.pending.entry(key.into()).or_default().clone();
            (
                Waiter {
                    cache: &self.cache,
                    key,
                    cell,
                },
                self.reset.subscribe(),
            )
        };
        let mut partial = String::new();
        let result = tokio::select! {
            biased;
            _=reset.changed()=>return None,
            value=waiter.cell.get_or_init(||async{
                let client=LlmClient::new(settings.clone(),api_key.map(String::from),self.transport.clone());
                client.translate_to_chinese(key,glossary,recent_context,&mut |delta|{
                    partial.push_str(delta);
                    if let Some(cb)=&mut on_partial{cb(&partial)}
                }).await.ok()
            })=>value.clone()
        };
        {
            let mut cache = self.cache.lock();
            if cache
                .pending
                .get(key)
                .is_some_and(|p| Arc::ptr_eq(p, &waiter.cell))
            {
                cache.pending.remove(key);
                if let Some(v) = &result {
                    cache.insert(key.into(), v.clone())
                }
            }
        }
        if let (Some(value), Some(cb)) = (&result, on_partial) {
            if &partial != value {
                cb(value)
            }
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn language_and_recency() {
        for (text, expected) in [
            ("OK?", true),
            ("OK", false),
            ("API 接口", false),
            ("Can we ship 今天", true),
        ] {
            assert_eq!(
                LiveTranslationService::needs_chinese_translation(text),
                expected
            )
        }
        let mut cache = Cache::default();
        for i in 0..256 {
            cache.insert(i.to_string(), i.to_string());
        }
        cache.get("0");
        cache.insert("256".into(), "新".into());
        assert!(cache.get("0").is_some());
        assert!(cache.get("1").is_none());
    }
}
