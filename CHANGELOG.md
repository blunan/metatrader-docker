# Changelog

## [2.3.4](https://github.com/blunan/metatrader-docker/compare/v2.3.3...v2.3.4) (2026-12-22)


### Bug Fixes

* **deps:** update image dependencies ([#97](https://github.com/blunan/metatrader-docker/issues/97)) ([87bb02a](https://github.com/blunan/metatrader-docker/commit/87bb02aed354b92ccd3c55a0fa3550196425358a))
* stop passing the login and single sign-on cookies on to Selkies ([#99](https://github.com/blunan/metatrader-docker/issues/99)) ([d3bffa5](https://github.com/blunan/metatrader-docker/commit/d3bffa5e498cb2a3791eb76f6500d9e90f07d430))

## [2.3.3](https://github.com/blunan/metatrader-docker/compare/v2.3.2...v2.3.3) (2026-12-17)


### Bug Fixes

* refresh Debian packages in CI builds daily, not from a stale cached layer ([#95](https://github.com/blunan/metatrader-docker/issues/95)) ([6c88c67](https://github.com/blunan/metatrader-docker/commit/6c88c675c5e851a7c2cea9691bbe128737cfd9f2))

## [2.3.2](https://github.com/blunan/metatrader-docker/compare/v2.3.1...v2.3.2) (2026-12-03)


### Bug Fixes

* **deps:** update dependency numpy to v2.5.5 ([#84](https://github.com/blunan/metatrader-docker/issues/84)) ([82bd935](https://github.com/blunan/metatrader-docker/commit/82bd935a90a29b254dc5a801ccff5b41c3b5e6ae))
* **deps:** update dependency winehq-staging to v11.23~trixie-1 ([#86](https://github.com/blunan/metatrader-docker/issues/86)) ([2c99823](https://github.com/blunan/metatrader-docker/commit/2c998233f686bad769f95150f018768ea8359585))
* **deps:** update ghcr.io/linuxserver/baseimage-selkies:debiantrixie docker digest to fd79232 ([#83](https://github.com/blunan/metatrader-docker/issues/83)) ([07ad9f5](https://github.com/blunan/metatrader-docker/commit/07ad9f51451ce1338b9439560ad41038d7ae6c50))

## [2.3.1](https://github.com/blunan/metatrader-docker/compare/v2.3.0...v2.3.1) (2026-12-03)


### Bug Fixes

* harden container privilege boundaries, Selkies locks and installer checks ([#81](https://github.com/blunan/metatrader-docker/issues/81)) ([a88e91b](https://github.com/blunan/metatrader-docker/commit/a88e91b7187d37ef4ad948d4ad2633746a60bf12))

## [2.3.0](https://github.com/blunan/metatrader-docker/compare/v2.2.0...v2.3.0) (2026-12-01)


### Features

* add a headless image ([#78](https://github.com/blunan/metatrader-docker/issues/78)) ([f6dbe1e](https://github.com/blunan/metatrader-docker/commit/f6dbe1e460b3f633742c7f45a798b39ea55ec6e3))

## [2.2.0](https://github.com/blunan/metatrader-docker/compare/v2.1.1...v2.2.0) (2026-12-01)


### Features

* compress and delete old MetaTrader journal files (MT_LOG_COMPRESS_DAYS, MT_LOG_DELETE_DAYS) ([#74](https://github.com/blunan/metatrader-docker/issues/74)) ([1237265](https://github.com/blunan/metatrader-docker/commit/1237265386169c05e15f61407624408996164d9b))
* report broker and EA status in the health check (MT_HEALTH, mt status) ([#72](https://github.com/blunan/metatrader-docker/issues/72)) ([00dae6f](https://github.com/blunan/metatrader-docker/commit/00dae6f2171dcf20caea343b406fe633448a7ab3))

## [2.1.1](https://github.com/blunan/metatrader-docker/compare/v2.1.0...v2.1.1) (2026-11-30)


### Bug Fixes

* build osslsigncode 2.16 from its signed source ([#67](https://github.com/blunan/metatrader-docker/issues/67)) ([a948ed0](https://github.com/blunan/metatrader-docker/commit/a948ed0b5c4c10decd47f85ce7f9be5d72dfb746))

## [2.1.0](https://github.com/blunan/metatrader-docker/compare/v2.0.0...v2.1.0) (2026-11-29)


### Features

* log MetaTrader's build and the Wine and WebView2 versions at each start ([#62](https://github.com/blunan/metatrader-docker/issues/62)) ([9025f04](https://github.com/blunan/metatrader-docker/commit/9025f04f96b826fbe19b81d8e933f7672e4b8411))

## [2.0.0](https://github.com/blunan/metatrader-docker/compare/v1.1.9...v2.0.0) (2026-11-29)


### ⚠ BREAKING CHANGES

* stop reading TLS_CERT_FILE, TLS_KEY_FILE and FILE_MANAGER_PATH ([#56](https://github.com/blunan/metatrader-docker/issues/56))
* tag images by month ([#54](https://github.com/blunan/metatrader-docker/issues/54))

### Features

* relicense under the MIT license ([#53](https://github.com/blunan/metatrader-docker/issues/53)) ([d2b05c8](https://github.com/blunan/metatrader-docker/commit/d2b05c8346ad35ad16b3260a1a521c0a86ee0799))
* stop reading TLS_CERT_FILE, TLS_KEY_FILE and FILE_MANAGER_PATH ([#56](https://github.com/blunan/metatrader-docker/issues/56)) ([61e55c9](https://github.com/blunan/metatrader-docker/commit/61e55c9301902ba3810c09a567cb2e5c0b8e4bec))
* tag images by month ([#54](https://github.com/blunan/metatrader-docker/issues/54)) ([5ef357e](https://github.com/blunan/metatrader-docker/commit/5ef357eef3f452c30cc4601a2f9123710ab6c1b9))

## [1.1.9](https://github.com/blunan/metatrader-docker/compare/v1.1.8...v1.1.9) (2026-11-28)


### Bug Fixes

* name the project MetaTrader in Docker, for search engines and link previews ([#51](https://github.com/blunan/metatrader-docker/issues/51)) ([f373d3a](https://github.com/blunan/metatrader-docker/commit/f373d3a63065579958d0e2d2fe79a61c18ff67e4))

## [1.1.8](https://github.com/blunan/metatrader-docker/compare/v1.1.7...v1.1.8) (2026-11-27)


### Bug Fixes

* **deps:** update ghcr.io/linuxserver/baseimage-selkies:debiantrixie docker digest to 793fc36 ([#47](https://github.com/blunan/metatrader-docker/issues/47)) ([5b386c9](https://github.com/blunan/metatrader-docker/commit/5b386c954a3d5847330d1b6870cf37fa0baccd4a))

## [1.1.7](https://github.com/blunan/metatrader-docker/compare/v1.1.6...v1.1.7) (2026-11-17)


### Bug Fixes

* **deps:** update dependency winehq-staging to v11.22~trixie-1 ([#40](https://github.com/blunan/metatrader-docker/issues/40)) ([74a07e4](https://github.com/blunan/metatrader-docker/commit/74a07e4943b8d8154fe6b9539c7e2c294948183f))

## [1.1.6](https://github.com/blunan/metatrader-docker/compare/v1.1.5...v1.1.6) (2026-11-17)


### Bug Fixes

* **deps:** update ghcr.io/linuxserver/baseimage-selkies:debiantrixie docker digest to 8ec2ec5 ([#41](https://github.com/blunan/metatrader-docker/issues/41)) ([8fd6e19](https://github.com/blunan/metatrader-docker/commit/8fd6e193dec9ee01789ed06fa7f633fd8c0f148e))

## [1.1.5](https://github.com/blunan/metatrader-docker/compare/v1.1.4...v1.1.5) (2026-11-14)


### Bug Fixes

* **deps:** update ghcr.io/linuxserver/baseimage-selkies:debiantrixie docker digest to d03d09e ([#38](https://github.com/blunan/metatrader-docker/issues/38)) ([63dcd9d](https://github.com/blunan/metatrader-docker/commit/63dcd9d0a30bf1de274a097f13a4fc412da974bb))

## [1.1.4](https://github.com/blunan/metatrader-docker/compare/v1.1.3...v1.1.4) (2026-11-09)


### Bug Fixes

* **deps:** update ghcr.io/linuxserver/baseimage-selkies:debiantrixie docker digest to d5e900e ([#32](https://github.com/blunan/metatrader-docker/issues/32)) ([c8648ef](https://github.com/blunan/metatrader-docker/commit/c8648efdb653b2974cc52aa9d72f79beb73da2c5))

## [1.1.3](https://github.com/blunan/metatrader-docker/compare/v1.1.2...v1.1.3) (2026-11-05)


### Bug Fixes

* **deps:** update ghcr.io/linuxserver/baseimage-selkies:debiantrixie docker digest to ad55311 ([#30](https://github.com/blunan/metatrader-docker/issues/30)) ([05b1dbe](https://github.com/blunan/metatrader-docker/commit/05b1dbe52db3133d886f6f3fc5b20d3eb35bdb76))

## [1.1.2](https://github.com/blunan/metatrader-docker/compare/v1.1.1...v1.1.2) (2026-11-02)

Updates WineHQ staging from 11.19 to 11.21 ([#26](https://github.com/blunan/metatrader-docker/pull/26)). Its image is listed in the [v1.1.2 release](https://github.com/blunan/metatrader-docker/releases/tag/v1.1.2).

## [1.1.1](https://github.com/blunan/metatrader-docker/compare/v1.1.0...v1.1.1) (2026-11-02)

Moves to a newer build of linuxserver.io's Selkies base image (`debiantrixie`, digest `7fa5ffe`) ([#24](https://github.com/blunan/metatrader-docker/pull/24)). Its image is listed in the [v1.1.1 release](https://github.com/blunan/metatrader-docker/releases/tag/v1.1.1).

## [1.1.0](https://github.com/blunan/metatrader-docker/compare/v1.0.0...v1.1.0) (2026-10-27)

Adds optional Python: with `MT_PYTHON=true`, the next start installs Windows Python 3.14 and MetaQuotes' `MetaTrader5` package (with `numpy`) into `/config`, after checking the installer's signature and the packages' hashes. It's off by default ([#21](https://github.com/blunan/metatrader-docker/pull/21)). Its image is listed in the [v1.1.0 release](https://github.com/blunan/metatrader-docker/releases/tag/v1.1.0).

## [1.0.0](https://github.com/blunan/metatrader-docker/releases/tag/v1.0.0) (2026-10-26)

The first image published as `ghcr.io/blunan/metatrader-docker` ([#19](https://github.com/blunan/metatrader-docker/pull/19)). Earlier builds were published as `ghcr.io/blunan/mt-browser` and then `ghcr.io/blunan/meta-trade-browser`, which get no more updates. Its image is listed in the [v1.0.0 release](https://github.com/blunan/metatrader-docker/releases/tag/v1.0.0).
