#!/usr/bin/env bash
# Build the precompiled StcAppItem row model used by the WPF UI.
# The UI still carries an embedded C# fallback, so a missing DLL cannot break it.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"

docker run --rm -v "$ROOT":/w -w /w mono:latest \
    mcs -target:library -sdk:4.5 -out:html/StcAppItem.dll tools/StcAppItem.cs

cp -a html/StcAppItem.dll stcwinutils-remote/StcAppItem.dll

smoke="$(mktemp /tmp/stcappitem-smoke.XXXXXX.cs)"
trap 'rm -f "$smoke"' EXIT
cat > "$smoke" <<'CS'
using System;

public class Smoke
{
    public static int Main()
    {
        var item = new StcAppItem();
        int changes = 0;
        item.PropertyChanged += (sender, args) =>
        {
            if (args.PropertyName == "Selected") { changes++; }
        };

        item.Selected = true;
        item.Selected = true;
        item.Selected = false;

        string busyLabel = "";
        string busyKind = "";
        item.SetRunState("Downloading 50%", "busy");
        busyLabel = item.StateLabel;
        busyKind = item.StateKind;
        item.SetRunState("", "");

        item.Cache = true;
        item.Name = "Test";
        item.Category = "Utilities";
        item.InstalledVersion = "1.2.3";
        item.Installed = true;

        Console.WriteLine("selected={0} changes={1} source={2} status={3} subtitle={4} state={5}/{6} busy={7}/{8}",
            item.Selected, changes, item.SourceLabel, item.StatusLabel, item.Subtitle,
            item.StateLabel, item.StateKind, busyLabel, busyKind);
        bool ok = changes == 2 && item.SourceLabel == "LOCAL" && item.StatusLabel == "cached"
            && busyLabel == "Downloading 50%" && busyKind == "busy"
            && item.StateLabel == "Installed 1.2.3" && item.StateKind == "installed";
        return ok ? 0 : 1;
    }
}
CS

docker run --rm -v "$ROOT":/w -v "$(dirname "$smoke")":/t -w /w mono:latest \
    bash -lc 'mcs -r:html/StcAppItem.dll -out:/t/stcappitem-smoke.exe /t/'"$(basename "$smoke")"' && MONO_PATH=/w/html mono /t/stcappitem-smoke.exe'

echo "Built: html/StcAppItem.dll ($(stat -c%s html/StcAppItem.dll) bytes)"
