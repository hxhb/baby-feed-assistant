# Baby Feed API Reference

Use this file for exact request fields and response boundaries. Call every endpoint through `scripts/query-api.sh`.

## Contents

1. Common rules
2. Babies
3. Feeding
4. Health
5. Sleep summary
6. Statistics
7. Memos
8. Reminder rules
9. Quick-record preferences
10. Timeline dates

## 1. Common rules

- Authentication: `Authorization: Bearer <API key>` is added by the wrapper.
- IDs are CUID strings.
- Write bodies are JSON. API responses serialize timestamps as UTC ISO strings.
- Date query parameters are Beijing dates in `YYYY-MM-DD` format.
- Use timezone-aware ISO timestamps for writes. Generate/normalize them with `time-helper.sh`.
- Baby, feeding, and health timestamps must be no more than one day in the future and no more than approximately 100 years in the past. Memos use the different range documented below.
- GET list endpoints return records for babies accessible to the authenticated user (`OWNER`, `EDITOR`, or `VIEWER` via family sharing). Writes require `EDITOR` or higher; deleting a baby profile requires `OWNER` (`403` otherwise).
- POST usually returns `201`; GET/PUT/DELETE return `200` on success.
- A write may emit a webhook asynchronously after the API response.

## 2. Babies

| Method | Endpoint | Purpose |
|---|---|---|
| GET | `/api/babies` | List babies, newest profile first |
| POST | `/api/babies` | Create a baby |
| GET | `/api/babies/:id` | Read one baby |
| PUT | `/api/babies/:id` | Partially update a baby |
| DELETE | `/api/babies/:id` | Delete a baby and cascading records |

Create fields:

| Field | Required | Value |
|---|---|---|
| `name` | yes | string, max 50 |
| `birthDate` | yes | ISO timestamp |
| `gender` | yes | `MALE` or `FEMALE` |

PUT accepts any subset of those fields. Always confirm DELETE because feeding, health, memo, and reminder records are related to the baby.

`birthDate` follows the common timestamp range. Do not create or update a profile with an unresolved or meaningfully future birth date even though the API allows a small clock-skew margin.

Baby response fields include `id`, `name`, `birthDate`, `gender`, `createdAt`, and `updatedAt`. `GET /api/babies` also returns `role` (`OWNER` | `EDITOR` | `VIEWER`), `relationLabel`, and `memberCount`.

## 3. Feeding

### List

`GET /api/feeding?babyId=ID[&date=YYYY-MM-DD]`

Sorted by `startTime` descending. Omit `date` to find the latest record across all history. Responses include the related `baby` object.

### Create

`POST /api/feeding`

Common required fields: `babyId`, `type`, `startTime`.

| Type | Required type fields | Optional type fields |
|---|---|---|
| `BREAST_MILK` | at least one of `leftBreastDuration`, `rightBreastDuration` | the other duration, `endTime` |
| `BREAST_MILK_BOTTLE` | `breastMilkAmount` | `endTime` |
| `FORMULA` | `formulaAmount` | `endTime` |
| `SOLID_FOOD` | `solidFoodName` | `solidFoodAmount`, `endTime` |

`notes` is optional for every type.

Validation ranges:

- Breast durations: integer `0-120` minutes per side.
- Bottle/formula amount: number `0-1000` ml.
- Solid-food name/amount: strings up to 200 characters.
- Notes: string up to 1000 characters.
- When both `startTime` and `endTime` exist, end cannot precede start.

Example:

```json
{
  "babyId": "ID",
  "type": "SOLID_FOOD",
  "startTime": "2026-06-04T12:00:00+08:00",
  "solidFoodName": "米粉",
  "solidFoodAmount": "30g"
}
```

### Update/delete

| Method | Endpoint | Behavior |
|---|---|---|
| PUT | `/api/feeding/:id?babyId=ID` | Partial update; changing `type` clears fields from the old type |
| DELETE | `/api/feeding/:id?babyId=ID` | Returns `{ "success": true }` |

PUT accepts `type`, all type-specific fields, `startTime`, `endTime` (`null` clears it), and `notes`. The merged record must still satisfy the selected type's required fields.

## 4. Health

### List

`GET /api/health?babyId=ID[&type=TYPE][&date=YYYY-MM-DD]`

Sorted by `recordedAt` descending.

- `type` only: full history for that type.
- `type` plus `date`: that type on the selected day.
- `date` only: all health types on that day. Cross-midnight ongoing `SLEEP` records (`sleepEndTime: null`) that started within the preceding 24 hours are also included so next-morning queries can find and close them.
- For daily sleep totals and cross-midnight segments, use `/api/sleep-summary` instead.
- A `type`-only response is history, not a freshness guarantee. For current-day status use `date`; for event-window analysis compare `recordedAt` against the rule's `triggerConfig.anchorTime` before presenting a row as part of that event.

### Create

`POST /api/health`

Common required fields: `babyId`, `type`, `recordedAt`. `notes` is optional for all types.

| Type | Required type fields | Optional type fields |
|---|---|---|
| `WEIGHT` | `weight` | none |
| `HEIGHT` | `height` | none |
| `TEMPERATURE` | `temperature` | none |
| `MEDICATION` | `medicationName` | `medicationDose` |
| `VACCINE` | `vaccineName`, `vaccineDoseNumber`, `vaccineTotalDoses` | `vaccineManufacturer` |
| `DIAPER` | `diaperType` | `diaperStatus` |
| `AD_VITAMIN` | at least one of `adGiven: true` or `vitaminDGiven: true` | the other boolean field |
| `SLEEP` | `sleepStartTime` | `sleepEndTime`, `sleepQuality` |
| `TOOTH_ERUPTION` | `toothCodes` | none |
| `CUSTOM` | `customName` | none |

Validation:

- `weight`: `0-100` kg; `height`: `0-200` cm; `temperature`: `30-45` °C.
- `diaperType`: `PEE`, `POOP`, or `BOTH`. `BOTH` contributes one pee and one poop in stats.
- Vaccine dose numbers are integers `1-20`, both are required, and current dose cannot exceed total doses.
- `adGiven` and `vitaminDGiven` are independent booleans on an `AD_VITAMIN` record; at least one must be true.
- `customName` is a non-empty string up to 100 characters. Other health text fields are at most 200 characters; notes are at most 1000.
- `CUSTOM` has no `customValue` or `customUnit` field. Put optional free-form detail in `notes`; never invent unsupported custom fields.
- `toothCodes` is an array containing `1-20` unique primary-tooth codes. Accepted codes are `51-55`, `61-65`, `71-75`, and `81-85`; permanent-tooth and unknown codes are rejected.
- Tooth codes use primary-dentition FDI quadrants from the baby's perspective: `5x` right upper, `6x` left upper, `7x` left lower, `8x` right lower. The second digit is `1` central incisor (门牙), `2` lateral incisor (侧门牙), `3` canine (尖牙), `4` first primary molar (第一乳磨牙), or `5` second primary molar (第二乳磨牙). Render side before jaw, for example `51` as `右上门牙` and `75` as `左下第二乳磨牙`.
- Multiple codes in one record are one simultaneous-eruption batch; never assign an order inside that batch. A tooth can be recorded only once per baby, and eruption time cannot precede that baby's birth time.
- Request and webhook shapes differ intentionally: create/update bodies use `toothCodes`; health-record responses use `toothEruptions: [{ "toothCode": "71" }]`; health webhooks expose `toothCodes`.
- If sleep end exists, it cannot precede sleep start. Ongoing sleep may omit `sleepEndTime`.
- When recording wake-up for an ongoing sleep, query `GET /api/health?babyId=ID&type=SLEEP&date=TODAY` first to find the open (`sleepEndTime: null`) record and close it with `PUT /api/health/:id?babyId=ID` (setting `sleepEndTime`, which also auto-syncs `recordedAt` if omitted). As a safeguard, `POST /api/health` with a completed `SLEEP` automatically closes a matching open sleep record whose `sleepStartTime` falls in `[sleepStartTime - 60min, sleepEndTime]`, and deduplicates repeated ongoing `SLEEP` starts within ±30 minutes.

Example ongoing sleep:

```json
{
  "babyId": "ID",
  "type": "SLEEP",
  "recordedAt": "2026-06-04T13:00:00+08:00",
  "sleepStartTime": "2026-06-04T13:00:00+08:00"
}
```

Example simultaneous tooth eruption:

```json
{
  "babyId": "ID",
  "type": "TOOTH_ERUPTION",
  "recordedAt": "2026-06-04T09:20:00+08:00",
  "toothCodes": ["71", "81"],
  "notes": "两颗下门牙一起萌出"
}
```

To answer eruption-order questions, query the complete `TOOTH_ERUPTION` history and sort events by `recordedAt` ascending, then `createdAt` ascending, then `id`. Count teeth across events: a single-tooth event is `第 N 颗`; a batch spanning counts N through M is `第 N-M 颗（同时）`. If the user names a tooth ambiguously, such as only saying “下门牙”, ask which side or whether both lower central incisors erupted together before writing.

### Update/delete

| Method | Endpoint | Behavior |
|---|---|---|
| PUT | `/api/health/:id?babyId=ID` | Partial update; changing `type` clears fields from the old type |
| DELETE | `/api/health/:id?babyId=ID` | Returns `{ "success": true }` |

PUT accepts `type`, all health fields including `vitaminDGiven`, `toothCodes`, and `customName`, `recordedAt`, and `notes`. The merged record must satisfy the effective type's business rules. Changing `type` clears fields belonging to the previous type. Updating a tooth-eruption record may retain its own codes but cannot claim a code already owned by another eruption record for that baby.

## 5. Sleep summary

`GET /api/sleep-summary?babyId=ID&date=YYYY-MM-DD`

Response:

```json
{
  "date": "2026-06-04",
  "totalMinutes": 545,
  "count": 2,
  "segments": [
    {
      "id": "RECORD_ID",
      "sleepStart": "2026-06-03T14:00:00.000Z",
      "sleepEnd": "2026-06-03T19:30:00.000Z",
      "segmentStart": "2026-06-03T16:00:00.000Z",
      "segmentEnd": "2026-06-03T19:30:00.000Z",
      "segmentMinutes": 210,
      "quality": null,
      "note": null,
      "isFullRecord": false
    }
  ]
}
```

Only completed sleeps with both start and end (and duration `<= 24` hours) contribute to the summary. A cross-midnight record is split at the Beijing `00:00` day boundary and overlapping intervals are merged. Use `sleepCycleTrend` / `nightSleepTrend` (or `/api/stats/day?include=sleepCycle`) rather than `/api/sleep-summary` when answering UI-aligned daily sleep totals or whole-night sleep questions.

## 6. Statistics

### Single-day summary (with optional declarative `include`)

`GET /api/stats/day?babyId=ID&date=YYYY-MM-DD[&include=feeding,health,sleepSegments,sleepCycle,growth,memo]`

Returns `date`, breast feeding count/duration, breast-bottle count/amount, formula count/amount, `solidFoodCount`, `adGiven`, `vitaminDGiven`, `peeCount`/`poopCount`, a natural-day sleep total (`sleepDurationMinutes` + `sleepCount`, cross-midnight records split at 00:00), and optional measured `weight`/`height`/`temperature`.

By default it does not return solid-food names/amounts, vaccine rows, medication rows, or individual sleep segments. Pass a comma-separated `include` parameter to project additional sections in the same request without introducing a separate schema:

- `feeding`: day's feeding records (`startTime` descending, same fields as `/api/feeding` without nested `baby`).
- `health`: day's health records (`recordedAt` descending, including `toothEruptions` and cross-midnight ongoing sleeps, without nested `baby`).
- `sleepSegments`: merged natural-day sleep segments identical to `/api/sleep-summary`'s `segments` (excluding dirty records `> 24` hours).
- `sleepCycle`: `{ "cycle": SleepCycleDay | null, "night": NightSleepEntry | null, "activeOngoingSleep": { id, startTime } | null }` computed with 12-hour lookback padding via `buildSleepTrend` + `findActiveOngoingSleep`, matching the App Dashboard and Stats UI.
- `growth`: `{ "latestWeight": { date, recordedAt, weight } | null, "latestHeight": { date, recordedAt, height } | null }`.
- `memo`: open memos within `[date - 1d, date + 1d]` (`scheduledAt` ascending).

Unknown `include` tokens return `400`. Older server instances that do not implement `include` ignore the parameter and return only the base summary; `scripts/day-snapshot.sh` automatically falls back to atomic endpoints when included keys are absent.

### Multi-day statistics

Use exactly one range form:

- `GET /api/stats?babyId=ID&days=N[&includeHistory=false]`, where `days` defaults to 7 and is `1-365`.
- `GET /api/stats?babyId=ID&startDate=YYYY-MM-DD&endDate=YYYY-MM-DD[&includeHistory=false]` for an inclusive custom range.

Custom ranges require both dates, cannot end after the current Beijing date, and cannot exceed 365 days. `startDate` cannot be later than `endDate`. When custom dates and `days` are both supplied, the custom dates take precedence. Passing `includeHistory=false` skips and omits the full-history arrays (`weightTrend`, `heightTrend`, `vaccineRecords`, `toothEruptionRecords`, `memoRecords`) to keep single-day or short-range payloads compact.

Important fields:

- `todayStats` and `lastDays`: milk totals, left/right duration, diapers, night feeding, **natural-day (`00:00`-split)** sleep totals/count (`sleepDurationMinutes`, `daytimeSleepMinutes`, `nightSleepMinutes`, `nightSleepBeforeMidnightMinutes`, `nightSleepAfterMidnightMinutes`), AD, and optional measurements. For a historical custom range that excludes today, `todayStats` is the range end day's row despite its legacy field name.
- `totalStats`: totals over the selected range.
- `weightTrend`, `heightTrend`: full history, ascending (omitted when `includeHistory=false`).
- `vaccineRecords`: full history, descending (omitted when `includeHistory=false`).
- `toothEruptionRecords`: full history, ascending by eruption time and creation time. Each item contains `id`, `date`, `recordedAt`, `createdAt`, `notes`, and `toothEruptions` (omitted when `includeHistory=false`).
- `sleepCycleTrend`: sleep aggregated by **wake-up day** (last night's whole night sleep + that day's daytime naps), matching the App Dashboard and Stats daily sleep chart. Each row has `date`, `nightDate` (bedtime date of the linked night, or `null`), `nightMinutes`/`nightSegmentCount`, `daytimeMinutes`/`daytimeCount`, `totalMinutes`/`sleepCount`, `nightBedtime`/`nightWakeTime`, `nightCrossesMidnight`, `isNightOngoing`, and `isIncomplete`. `isIncomplete` rows (today, or a night still in progress) are excluded from multi-day averages.
- `nightSleepTrend`: whole-night sleep aggregated by **bedtime night** (`nightDate`), matching the Stats night-sleep chart. Each entry has `nightDate`, `nextDate`, `bedtime`, `wakeTime` (`null` if ongoing), `bedtimeOffsetMinutes`/`wakeOffsetMinutes` (relative to 18:00), `totalMinutes`, `beforeMidnightMinutes`, `afterMidnightMinutes`, `daySplits`, `segmentCount`, `wakeGapMinutes` (total awake time between night segments), `crossesMidnight`, `isOngoing`, and `segments`. Night classification rules: cross-midnight sleeps, `00:00–06:00` starts (attributed to previous night), late-evening starts `>= 19:00` ending `>= 21:30` (or lasting `>= 90` min and ending `>= 21:00`), and morning continuation naps starting `06:00–07:00` within `90` min of the night's wake time all belong to night sleep; records `> 24` hours and ghost ongoing sleeps superseded by a later completed sleep are ignored.
- `medicationRecords`: only within the selected range.
- `memoRecords`: all memos (omitted when `includeHistory=false`).
- `feedingIntervals` and `feedingHeatmap`: only within the selected range.
- `babyBirthDate`: Beijing `YYYY-MM-DD`; `babyGender`: `MALE`, `FEMALE`, or `null`.

The HTTP `/api/stats` route does not expose solid-food names/amounts or a BMI field (it now includes `solidFoodCount` and `vitaminDGiven` per day on updated servers; if `vitaminDGiven` is absent on an older deployment, query full `AD_VITAMIN` health history and filter by Beijing date for a vitamin D range). BMI shown by the UI is derived from growth records. `sleepDurationMinutes` is already cumulative and must not be augmented manually.

## 7. Memos

| Method | Endpoint | Purpose |
|---|---|---|
| GET | `/api/memo?babyId=ID&completed=false&date=DATE&rangeDays=N` | List memos, sorted by schedule ascending |
| POST | `/api/memo` | Create a one-time memo |
| PUT | `/api/memo/:id?babyId=ID` | Partial update or complete a memo |
| DELETE | `/api/memo/:id?babyId=ID` | Delete a memo |

GET rules:

- `completed` is `true` or `false`.
- `rangeDays` requires `date`, defaults to 7 when date is present, and supports `1-365`.
- The range is centered on `date` (`date - N` through `date + N`).

POST requires `babyId`, `title` (1-100 non-whitespace characters), and `scheduledAt`. `content` is optional up to 500 characters. `scheduledAt` may be up to five years in the future or approximately 100 years in the past.

PUT accepts `title`, `content`, `scheduledAt`, and `completed`. Setting `completed: true` sets `completedAt`; setting false clears it.

Memos are one-time scheduled tasks. They are not recurring reminder rules.

## 8. Reminder rules

| Method | Endpoint | Purpose |
|---|---|---|
| GET | `/api/reminders[?babyId=ID&enabled=true|false]` | List rules |
| POST | `/api/reminders` | Create a rule, maximum 50 per user |
| PUT | `/api/reminders/:id` | Partial update/toggle a rule |
| DELETE | `/api/reminders/:id` | Delete a rule |
| GET | `/api/reminders/config` | Read auto-vaccine settings |
| PUT | `/api/reminders/config` | Update auto-vaccine settings |
| GET | `/api/reminders/logs?ruleId=ID&limit=50&offset=0` | Read durable reminder execution logs (`limit` max 100) |
| DELETE | `/api/reminders/logs[?ruleId=ID]` | Clear logs; confirm first |

POST requires:

- `name` (max 100), `babyId`, `triggerType`, `triggerConfig`, `notifyTitle` (max 200).
- Optional `notifyBody` (max 500), `advanceMinutes` (`0-1440`), `enabled`, `activeSchedule`, `startsAt`, `expiresAt`.

Trigger configurations:

```json
{ "sourceType": "feeding", "intervalMinutes": 180, "filterCondition": { "type": ["FORMULA"] } }
```

```json
{ "cronExpr": "0 11 * * *" }
```

```json
{ "anchorTime": "2026-06-04T10:00:00+08:00", "windowHours": 72, "repeatIntervalMinutes": 300 }
```

- `triggerType` is `interval`, `cron`, or `event_window`.
- Interval `sourceType` is `feeding` or `health`; `intervalMinutes` is `1-129600`.
- Cron uses a five-field expression and cannot be `* * * * *`.
- Event window requires `anchorTime`, `windowHours` (`0.1-720`), and `repeatIntervalMinutes` (`1-14400`).
- `activeSchedule` is an object shaped as `{ "windows": [{ "start": "HH:mm", "end": "HH:mm" }] }` and can contain up to 10 windows.
- Supported template variables include `{{babyName}}`, `{{ruleName}}`, `{{now}}`, and `{{elapsed}}`.

PUT accepts the mutable rule fields above and also `babyId`. A changed baby must be accessible to the authenticated user with `EDITOR` role and resets `nextCheckAt`, as do scheduling changes.

Use cron for generic daily reminders; do not assume every cron reminder maps to a health record. Event-window rules created by the current UI are vaccine-monitoring rules, but API-created event windows may be generic.

## 9. Quick-record preferences

| Method | Endpoint | Purpose |
|---|---|---|
| GET | `/api/user/quick-records` | Return `{ "keys": [...] }` for the current user |
| PUT | `/api/user/quick-records` | Replace the ordered quick-record keys |

PUT body shape: `{ "keys": ["BREAST_MILK", "FORMULA", "GROUP_HEALTH", "GROUP_MEMO"] }`.

The array must be non-empty, unique, and contain only these values:

- Group keys: `GROUP_FEEDING`, `GROUP_HEALTH`, `GROUP_MEMO`.
- Feeding keys: `BREAST_MILK`, `BREAST_MILK_BOTTLE`, `FORMULA`, `SOLID_FOOD`.
- Health keys: `WEIGHT`, `HEIGHT`, `TEMPERATURE`, `MEDICATION`, `VACCINE`, `DIAPER`, `AD_VITAMIN`, `SLEEP`, `TOOTH_ERUPTION`, `CUSTOM`.

The default keys are `BREAST_MILK`, `FORMULA`, `GROUP_HEALTH`, and `GROUP_MEMO`. This preference is user-wide and does not require baby selection.

## 10. Timeline dates

`GET /api/timeline-dates?babyId=ID`

Returns Beijing `YYYY-MM-DD` strings containing feeding, health, or memo records. Use it to discover dates, not to fetch record details.
