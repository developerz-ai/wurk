# Unreleased

### Fixed

- **Dashboard links work again when the dashboard is mounted under a path**, such as `/wurk`. In 1.25.0 and 1.25.1 the sidebar and most links on the pages dropped the mount path, so `/wurk` linked to `/busy` instead of `/wurk/busy` and the host app answered 404. Opening a page by its URL still worked. The sidebar marks the current page again too.
