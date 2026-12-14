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
- GET list endpoints return only records owned by the authenticated user.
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

Baby response fields include `id`, `name`, `birthDate`, `gender`, `createdAt`, and `updatedAt`.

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

Only completed sleeps with both start and end contribute to the summary. A cross-midnight record is split at the Beijing day boundary.

## 6. Statistics

### Single-day milk summary

`GET /api/stats/day?babyId=ID&date=YYYY-MM-DD`

Returns `date`, breast feeding count/duration, breast-bottle count/amount, formula count/amount, `solidFoodCount`, `adGiven`, `vitaminDGiven`, `peeCount`/`poopCount`, a natural-day sleep total (`sleepDurationMinutes` + `sleepCount`, cross-midnight records split at 00:00), and optional measured `weight`/`height`/`temperature`.

It does not return solid-food names/amounts, vaccine rows, or medication rows. Query `/api/feeding` for solid-food records and `/api/health?babyId=ID&type=TYPE&date=YYYY-MM-DD` for vaccines or medication. Only completed sleep counts; use `/api/sleep-summary` for individual segments or ongoing sleep.

### Multi-day statistics

Use exactly one range form:

- `GET /api/stats?babyId=ID&days=N`, where `days` defaults to 7 and is `1-365`.
- `GET /api/stats?babyId=ID&startDate=YYYY-MM-DD&endDate=YYYY-MM-DD` for an inclusive custom range.

Custom ranges require both dates, cannot end after the current Beijing date, and cannot exceed 365 days. `startDate` cannot be later than `endDate`. When custom dates and `days` are both supplied, the custom dates take precedence.

Important fields:

- `todayStats` and `lastDays`: milk totals, left/right duration, diapers, night feeding, sleep totals/count, AD, and optional measurements. For a historical custom range that excludes today, `todayStats` is the range end day's row despite its legacy field name.
- `totalStats`: totals over the selected range.
- `weightTrend`, `heightTrend`: full history, ascending.
- `vaccineRecords`: full history, descending.
- `toothEruptionRecords`: full history, ascending by eruption time and creation time. Each item contains `id`, `date`, `recordedAt`, `createdAt`, `notes`, and `toothEruptions`.
- `sleepCycleTrend`: sleep aggregated by **wake-up day** (last night's whole sleep + that day's naps), matching the UI's daily sleep chart. Each row has `date`, `nightDate` (the bedtime date of the linked night, or `null`), `nightMinutes`/`nightSegmentCount`, `daytimeMinutes`/`daytimeCount`, `totalMinutes`/`sleepCount`, `nightBedtime`/`nightWakeTime`, `nightCrossesMidnight`, `isNightOngoing`, and `isIncomplete`. `isIncomplete` rows (today, or a night still in progress) are excluded from the UI's daily average. `lastDays` sleep fields remain natural-day totals, so do not mix the two when answering "how long did the baby sleep".
- `medicationRecords`: only within the selected range.
- `memoRecords`: all memos.
- `feedingIntervals` and `feedingHeatmap`: only within the selected range.
- `babyBirthDate`: Beijing `YYYY-MM-DD`; `babyGender`: `MALE`, `FEMALE`, or `null`.

The HTTP `/api/stats` route currently does not expose solid-food names/amounts, `vitaminDGiven`, or a BMI field. Query full `AD_VITAMIN` health history and filter by Beijing date for a vitamin D range. BMI shown by the UI is derived from growth records. `sleepDurationMinutes` is already cumulative and must not be augmented manually.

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
| GET | `/api/reminders/logs?ruleId=ID&limit=50&offset=0` | Read in-memory execution logs |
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

PUT accepts the mutable rule fields above and also `babyId`. A changed baby must belong to the authenticated user and resets `nextCheckAt`, as do scheduling changes.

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
