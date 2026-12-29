The Electron Windows staging feed's public metadata as it was on 2026-12-10T18:30:01Z, fetched read-only, with no
credential, from `https://cue-release.afk.surf/comma/electron/staging/win32/` (`releases.staging.json`,
`assets.staging.json`, `RELEASES-staging`, `setup.staging.txt`). `fixture.mjs` builds the drills' old feed from its
shape: the same keys and entries, with small stand-in packages whose hashes and sizes are their own.

`prod/` holds the Electron Windows production feed's public metadata as it was on 2026-12-18T02:19Z, fetched the same
way from `https://cue-release.afk.surf/comma/electron/prod/win32/` (`releases.prod.json`, `assets.prod.json`,
`RELEASES-prod`, `setup.prod.txt`), for the prod drills.

`mac/` holds the Electron macOS staging feed's public metadata as it was on 2026-12-22T09:06Z, fetched the same way
from `https://cue-release.afk.surf/comma/electron/staging/` (`releases.staging.json`, `assets.staging.json`,
`RELEASES-staging`, `dmg.staging.txt`), for the macOS staging drills.
