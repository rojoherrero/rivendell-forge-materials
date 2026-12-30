use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

use chrono::{NaiveDate, Utc};
use tracing_subscriber::fmt::MakeWriter;

type DateClock = Box<dyn Fn() -> NaiveDate + Send + Sync>;

struct DailyFileState {
    current_date: NaiveDate,
    file: File,
}

/// Concurrency-safe writer that appends log lines to `<dir>/<prefix>-YYYY-MM-DD.log`
/// (UTC) and rolls over automatically when the UTC date changes.
pub struct DailyFileWriter {
    dir: PathBuf,
    prefix: String,
    clock: DateClock,
    state: Mutex<DailyFileState>,
}

impl DailyFileWriter {
    pub fn new(dir: impl Into<PathBuf>, prefix: impl Into<String>) -> io::Result<Self> {
        Self::with_clock(dir, prefix, Box::new(|| Utc::now().date_naive()))
    }

    pub fn with_clock(
        dir: impl Into<PathBuf>,
        prefix: impl Into<String>,
        clock: DateClock,
    ) -> io::Result<Self> {
        let dir = dir.into();
        let prefix = prefix.into();
        fs::create_dir_all(&dir)?;

        let today = (clock)();
        let file = open_log_file(&dir, &prefix, today)?;

        Ok(Self {
            dir,
            prefix,
            clock,
            state: Mutex::new(DailyFileState {
                current_date: today,
                file,
            }),
        })
    }

    fn write_all_bytes(&self, buf: &[u8]) -> io::Result<()> {
        let mut state = self
            .state
            .lock()
            .map_err(|_| io::Error::other("daily log writer mutex poisoned"))?;

        let today = (self.clock)();
        if state.current_date != today {
            state.file = open_log_file(&self.dir, &self.prefix, today)?;
            state.current_date = today;
        }

        state.file.write_all(buf)
    }

    fn flush_file(&self) -> io::Result<()> {
        let mut state = self
            .state
            .lock()
            .map_err(|_| io::Error::other("daily log writer mutex poisoned"))?;
        state.file.flush()
    }
}

fn open_log_file(dir: &Path, prefix: &str, date: NaiveDate) -> io::Result<File> {
    let filename = format!("{prefix}-{}.log", date.format("%Y-%m-%d"));
    OpenOptions::new()
        .create(true)
        .append(true)
        .open(dir.join(filename))
}

/// `MakeWriter` that tees every formatted tracing event to both `stdout` and a
/// `DailyFileWriter`.
#[derive(Clone)]
pub struct StdoutAndDailyFile {
    file: Arc<DailyFileWriter>,
}

impl StdoutAndDailyFile {
    pub fn new(file: DailyFileWriter) -> Self {
        Self {
            file: Arc::new(file),
        }
    }
}

pub struct TeeWriter {
    stdout: io::Stdout,
    file: Arc<DailyFileWriter>,
}

impl Write for TeeWriter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.stdout.write_all(buf)?;
        self.file.write_all_bytes(buf)?;
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        self.stdout.flush()?;
        self.file.flush_file()
    }
}

impl<'a> MakeWriter<'a> for StdoutAndDailyFile {
    type Writer = TeeWriter;

    fn make_writer(&'a self) -> Self::Writer {
        TeeWriter {
            stdout: io::stdout(),
            file: Arc::clone(&self.file),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU8, Ordering};

    #[test]
    fn daily_file_writer_creates_and_rolls_over_by_utc_date() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let day = Arc::new(AtomicU8::new(1));
        let day_clock = Arc::clone(&day);

        let writer = DailyFileWriter::with_clock(
            tmp.path(),
            "materials",
            Box::new(move || {
                if day_clock.load(Ordering::SeqCst) == 1 {
                    NaiveDate::from_ymd_opt(2026, 12, 29).unwrap()
                } else {
                    NaiveDate::from_ymd_opt(2026, 12, 30).unwrap()
                }
            }),
        )
        .expect("init daily writer");

        writer.write_all_bytes(b"{\"msg\":\"day1\"}\n").unwrap();
        writer.flush_file().unwrap();

        day.store(2, Ordering::SeqCst);
        writer.write_all_bytes(b"{\"msg\":\"day2\"}\n").unwrap();
        writer.flush_file().unwrap();

        let day1 = fs::read_to_string(tmp.path().join("materials-2026-12-29.log")).unwrap();
        let day2 = fs::read_to_string(tmp.path().join("materials-2026-12-30.log")).unwrap();
        assert_eq!(day1, "{\"msg\":\"day1\"}\n");
        assert_eq!(day2, "{\"msg\":\"day2\"}\n");
    }

    #[test]
    fn daily_file_writer_appends_to_existing_file() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let fixed_date = NaiveDate::from_ymd_opt(2026, 12, 30).unwrap();

        let w1 = DailyFileWriter::with_clock(tmp.path(), "materials", Box::new(move || fixed_date))
            .unwrap();
        w1.write_all_bytes(b"first\n").unwrap();
        drop(w1);

        let w2 = DailyFileWriter::with_clock(tmp.path(), "materials", Box::new(move || fixed_date))
            .unwrap();
        w2.write_all_bytes(b"second\n").unwrap();

        let content = fs::read_to_string(tmp.path().join("materials-2026-12-30.log")).unwrap();
        assert_eq!(content, "first\nsecond\n");
    }

    #[test]
    fn stdout_and_daily_file_tees_writes_and_flushes() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let fixed_date = NaiveDate::from_ymd_opt(2026, 12, 30).unwrap();
        let daily =
            DailyFileWriter::with_clock(tmp.path(), "materials", Box::new(move || fixed_date))
                .unwrap();
        let tee_maker = StdoutAndDailyFile::new(daily);
        let mut writer = tee_maker.make_writer();
        let n = writer.write(b"{\"level\":\"INFO\"}\n").unwrap();
        assert_eq!(n, 17);
        writer.flush().unwrap();

        let content = fs::read_to_string(tmp.path().join("materials-2026-12-30.log")).unwrap();
        assert_eq!(content, "{\"level\":\"INFO\"}\n");
    }
}
