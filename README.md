# Curtains Up data feed

The show data the Curtains Up app downloads. Built from Wikipedia (CC BY-SA) and Wikidata (CC0), plus
files kept by hand. Published with GitHub Pages at <https://rderr27-del.github.io/curtainsup-data/> and rebuilt
by GitHub Actions (`.github/workflows/weekly-feed.yml`) every Monday, whenever `off-broadway.json`, `extras.json`
or the builder is pushed, and from the Actions tab's "Run workflow" button. Each run commits the updated
`registry.json` and `site/`. If Wikipedia's tables look broken, the run fails and last week's feed stays up.

The text taken from Wikipedia (show summaries) is CC BY-SA 4.0: reuse it with credit to Wikipedia and under the same
license. Wikidata ids are CC0. Dates, titles and theaters are facts.

## Files

| File | What it is |
|---|---|
| `build-feed.ps1` | The builder. Run `powershell -ExecutionPolicy Bypass -File build-feed.ps1`. About five requests to Wikipedia's API. |
| `off-broadway.json` | **Kept by hand.** Off-Broadway shows (title, type, theater, stage, dates, optional article) and the theaters' addresses. No free source lists them; dates are written down by hand from TDF's Show Finder and news reports (facts only). Commercial houses and nonprofit seasons; check every couple of weeks. Background in `off-broadway-theaters.md`. |
| `extras.json` | **Kept by hand.** Weekly schedules and current stars, and corrections to anything taken from Wikipedia. Keyed by show id. |
| `registry.json` | Every production the feed has ever listed. Written by the builder; commit it, because it keeps ids stable and keeps closed shows' details. |
| `backfill-history.ps1` | **One-time** (Dec 2026). Added the Broadway productions of the three years before the feed began, for the app's Theaters pages: it reads one old revision a week of Wikipedia's *Broadway theatre* article (back to Dec 2023; the table there has the same columns), follows each production through them, and adds the closed ones to `registry.json` with the details the builder reads (summary, first preview, Wikidata, Tonys). Uses the builder's own functions, ids and request pacing; `-DryRun` reports without writing. Shows that never reached the current-productions table aren't added; a show dropped without a closing date gets the last week it was listed. Then run the builder to publish. |
| `site/shows.json` | Published: every show (current, upcoming and closed). |
| `site/manifest.json` | Published: feed version and each file's size and SHA-256, the same scheme as Now Showing. |

## Where each field comes from

| Field | Source |
|---|---|
| `title`, `type` (Musical / Play / Special), `theater`, `address`, `opening`, `closing`, `openRun` | The tables in Wikipedia's *Broadway theatre* article ("Broadway theaters and current productions", "Upcoming productions"). |
| `openingLabel` | Same tables, when there's no exact date yet ("Fall 2027"). |
| `firstPreview` | The show's article: the latest date in a sentence about previews that falls 1–120 days before opening. |
| `summary` | The show's article: the intro's first paragraph, up to about 600 characters. |
| `wikipedia`, `wikidata` | The show's article and its Wikidata item. |
| `tonys` | A list of `{award, year}` from Wikipedia's *Tony Award for* *Best Musical*, *Best Play*, *Best Revival of a Musical*, *Best Revival of a Play* and *Best Original Score* pages (the shaded winner row under each year). Counted only when the winning article is this show's and the year is its opening season (opening year or the next June), so a revival of an old winner doesn't get the original's awards. If any page can't be read (too few winners found), last week's values are kept. Replaced `tonyWin` / `tonyYear` on Dec 2, 2026; the builder converts old registry entries. |
| `schedule`, `stars` | `extras.json` only. |
| `district` | `Broadway` for shows from Wikipedia's tables, `Off-Broadway` for shows from `off-broadway.json`. A Broadway and an Off-Broadway production never share an id. |
| `stage` | Off-Broadway only: the stage within a house with several ("Stage 4" at New World Stages). |
| `nytPick` | `extras.json` only: the production was a New York Times Critic's Pick. The Times has no theater API (checked Dec 1, 2026), so it's checked by hand; only the fact is stored. Missing means false. |

The feed stores **dates, never a status**. The app works out Announced, In Previews, Running, Closing and Closed
from the dates each day (see `../DESIGN.md`).

## Ids

A show's id is its title as a slug (`and-juliet`, `oh-mary`) and never changes, so people's lists keep pointing at
it. A later production with the same title (a revival) gets the year added (`the-sound-of-music-2027`). A listing
matches an existing show when it has the same article or the same title, unless that show had already closed
before the new one opens.

## Safety checks

- If fewer than 25 current productions are found, the builder stops and writes nothing (the table was blanked
  by vandalism or reorganized).
- A show that disappears from Wikipedia while it still had no closing date, or one still ahead, is marked closed on
  the day it was last seen. If it reappears, it matches its old entry and gets its dates back.
- A new feed version is written only when `shows.json` changed.
- Theater names: an upcoming show takes the current table's spelling of its theater ("Theater" and "Theatre" alike), so
  the app doesn't list one house twice (Dec 2026: the Stephen Sondheim).

## Known gaps (Dec 1, 2026)

- **Schedules and stars** are empty until filled in `extras.json`.
- **First previews** are missing for some shows whose articles don't say (e.g. *Awake and Sing!*, *Three Days of
  Rain*). For shows still to open, add `firstPreview` in `extras.json`, or the app will show them as Coming Soon
  until opening night.
- Wikipedia sometimes lists a show that's no longer happening (Dec 2026: *The Full Monty*, replaced by
  *Rhinoceros*). It drops off when Wikipedia removes it.
- Shows without a Wikipedia article (*860*, *Mix and Master*, *Now You See Me Live*) have no summary.
