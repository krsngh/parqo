# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project aims
to follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed

- The search banner no longer stays on "Routing to ..." when a route can't be
  loaded.

## [0.1.0]

First public version.

### Added

- Interactive Delhi parking map with colour-coded availability pins and a
  right-hand spot list that can be hidden.
- Catalogue of 63 Delhi listings: public lots and streets, malls, monuments,
  district centres and owner-rented private driveways and society slots.
- Filters (public, private, EV charging, open now, watching) and sorting by
  distance or price.
- Route-aware search that shows only spots along the way to a destination.
- Park & Ride: nearest Delhi Metro parking when a destination or spot is full.
- Per-spot tariff wording, EV connector type and speed, and owner hours with a
  live "available now" indicator for private spots.
- Watch a spot and get notified when it opens.
- Driver status reports with real-time updates and "confirmed by N drivers".
- Spot suggestions through a form and map pin, held in a moderation queue.
- Database rules: 1 km proximity, per-spot cooldown, hourly cap and
  server-stamped timestamps for reports; daily cap for suggestions.
- Installable PWA with an offline page, generated icons, `robots.txt` and a
  sitemap.
- Content Security Policy and security headers; rate-limited, validated
  geocoding and routing proxies.
- Privacy page, accessible dialogs and reduced-motion support.
- Unit tests, GitHub Actions CI and project documentation.

[Unreleased]: https://github.com/krsngh/parqo/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/krsngh/parqo/releases/tag/v0.1.0
