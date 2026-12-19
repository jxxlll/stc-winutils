# Python templates

## Catalog entry — hosted installer

```json
{
  "Name": "Example App",
  "File": "Example.exe",
  "Args": "/S",
  "Type": "exe",
  "Url": "https://vendor.example/downloads/ExampleSetup.exe",
  "Latest": { "Kind": "static" },
  "Verify": { "Signature": "required", "Publisher": "Example Corp" },
  "AutoUpdate": true,
  "Category": "Utilities",
  "CttId": "example",
  "WingetId": "Example.Example",
  "Homepage": "https://vendor.example/",
  "Description": "One sentence describing the app.",
  "Foss": false,
  "License": "Proprietary",
  "Source": "local",
  "Cache": true
}
```

`Latest.Kind` may be `github`, `node-lts`, `python`, `7zip`, `winrar`, `vlc`,
`slack`, `libreoffice`, `hwinfo`, `edge`, `winget`, `static`. For `static` add
`VersionRegex` when the version is not derivable from the filename.

## Catalog entry — winget only (no URL)

```json
{
  "Name": "Chromium",
  "Category": "Browsers",
  "CttId": "chromium",
  "WingetId": "Hibbiki.Chromium",
  "File": "Chromium.exe",
  "Type": "winget",
  "Args": "",
  "Source": "winget",
  "Cache": false,
  "AutoUpdate": false,
  "Homepage": "https://www.chromium.org/",
  "Description": "…",
  "Foss": true,
  "License": "Open source"
}
```

## Catalog entry — local ISO (manual refresh)

```json
{
  "Name": "Example Suite",
  "File": "Example.Suite.iso",
  "Type": "iso",
  "Args": "/configure configuration.xml",
  "IsoEntry": "setup.exe",
  "Latest": { "Kind": "manual" },
  "Verify": { "Signature": "none" },
  "AutoUpdate": false,
  "Source": "local",
  "Cache": true
}
```

## New subcommand

```python
def cmd_frobnicate(args) -> list[dict[str, Any]]:
    catalog = load_catalog()
    records: list[dict[str, Any]] = []
    for category, app in select_apps(catalog, args.only, args.app):
        key = app_key(category, app)
        records.append({"file": key, "name": app.get("Name"), "status": "ok"})
        log.info("[OK] %s", key)
    if args.json:
        emit_json(records)
    else:
        print_table(["FILE", "NAME", "STATUS"],
                    [[r["file"], r["name"], r["status"]] for r in records])
    return records


# in build_parser():
p = sub.add_parser("frobnicate", help="one-line description")
add_selection(p)
p.add_argument("--json", action="store_true", help="machine-readable output")
p.set_defaults(func=cmd_frobnicate)
```

Mutating commands (`update`, `download`, `baseline`) are wrapped by
`exclusive_lock()` and write a status document; a read-only command should not.

## New resolver kind

```python
def _resolve_example(app: dict[str, Any], refresh: bool) -> Resolution:
    url = app["Url"]
    version = version_from_url(app)
    return Resolution(
        kind="example",
        url=url,
        version=version,
        installer_type=app.get("Type"),
    )
```

Register it in the `resolve_app` dispatch (`elif kind == "example":`) and add a
`version_from_url` case with a unit test.

## Status record

```python
record = {
    "file": key,
    "name": app.get("Name"),
    "status": "current",          # current|update|missing|modified|manual|winget|failed
    "detail": evaluation.detail,
    "version": resolution.version,
    "sha256": digest,
    "signature": "ok",            # ok|failed|unsigned|not-checked
    "publisher": verify.publisher if verify else None,
}
```

## Writes

```python
atomic_write_json(path, data)          # 2-space, UTF-8, fsync + replace
atomic_write_text(path, text)          # same, caller supplies formatting
```

Never `path.write_text(json.dumps(...))` directly: it truncates on failure and
skips fsync.
