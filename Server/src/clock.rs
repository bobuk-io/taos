//! The wall clock, as the numbers the broker stores and compares.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

const DAY_MS: i64 = 86_400_000;

fn since_epoch() -> Duration {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default()
}

pub fn unix_seconds() -> i64 {
    since_epoch().as_secs() as i64
}

pub fn unix_millis() -> i64 {
    since_epoch().as_millis() as i64
}

pub fn unix_nanos() -> i64 {
    since_epoch().as_nanos() as i64
}

/// The UTC day, counted from 1 January 1970.
pub fn utc_day() -> i64 {
    unix_millis().div_euclid(DAY_MS)
}

/// `2026-12-28 09:05`, in UTC; `None` outside the years 1970 to 9999.
pub fn utc_minute(unix_ms: i64) -> Option<String> {
    let days = unix_ms.div_euclid(DAY_MS);
    if !(0..2_932_897).contains(&days) {
        return None;
    }
    let minutes = unix_ms.rem_euclid(DAY_MS) / 60_000;
    // Days to a civil date, in 400-year eras that start on 1 March.
    let shifted = days + 719_468;
    let era = shifted / 146_097;
    let day_of_era = shifted % 146_097;
    let year_of_era = (day_of_era - day_of_era / 1_460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_from_march = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_from_march + 2) / 5 + 1;
    let month = if month_from_march < 10 { month_from_march + 3 } else { month_from_march - 9 };
    let year = era * 400 + year_of_era + i64::from(month <= 2);
    Some(format!("{year:04}-{month:02}-{day:02} {:02}:{:02}", minutes / 60, minutes % 60))
}

#[cfg(test)]
mod tests {
    use super::utc_minute;

    #[test]
    fn dates_are_civil_and_bounded() {
        for (unix_ms, text) in [
            (0, "1970-01-01 00:00"),
            (951_782_399_999, "2000-02-28 23:59"),
            (951_782_400_000, "2000-02-29 00:00"),
            (1_709_251_199_000, "2024-02-29 23:59"),
            (1_798_416_000_000, "2026-12-28 00:00"),
            (1_798_761_600_000, "2027-01-01 00:00"),
            (4_107_542_400_000, "2100-03-01 00:00"),
            (253_402_300_799_999, "9999-12-31 23:59"),
        ] {
            assert_eq!(utc_minute(unix_ms).as_deref(), Some(text));
        }
        for outside in [-1, 253_402_300_800_000, i64::MAX, i64::MIN] {
            assert_eq!(utc_minute(outside), None);
        }
    }
}
