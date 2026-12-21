#!/bin/bash
# Writes the Finder Quick Actions into the given directory: "Convert to EPUB.workflow"
# (for PDFs) and "Clean Up EPUB.workflow" (for EPUBs).
#
#   Scripts/make-quick-action.sh <output-dir>
#
# Both run pdf2epub on each selected file (looking in ~/bin, /usr/local/bin and
# /opt/homebrew/bin) with a progress window, and posts a notification when each finishes.
set -euo pipefail

out="${1:?usage: make-quick-action.sh <output-dir>}"

# make_action <menu name> <file type> <text in --help that shows a pdf2epub can do this>
make_action() {
local menu="$1" uti="$2" needs="$3"
local input=com.apple.Automator.fileSystemObject
[ "$uti" = com.adobe.pdf ] && input="$input.PDF"
local wf="$out/$menu.workflow"
rm -rf "$wf"
mkdir -p "$wf/Contents"

# The shell script the action runs. Kept free of characters that need XML escaping
# other than & < > (escaped below).
read -r -d '' SCRIPT <<'SH' || true
# Use an installed pdf2epub that has the progress window; an older copy elsewhere
# (say, from a previous install) would reject the flag.
FLAGS=""
for dir in "$HOME/bin" /usr/local/bin /opt/homebrew/bin; do
  [ -x "$dir/pdf2epub" ] || continue
  if "$dir/pdf2epub" --help 2>/dev/null | grep -q "@NEEDS@"; then
    PDF2EPUB="$dir/pdf2epub"; FLAGS="--progress-window"; break
  fi
  [ -z "${OLDER:-}" ] && OLDER="$dir/pdf2epub"
done
notify() {
  /usr/bin/osascript - "$1" "$2" <<'OSA'
on run argv
  display notification (item 2 of argv) with title (item 1 of argv)
end run
OSA
}
# An older version can still convert PDFs, but knows nothing about cleaning up EPUBs.
[ -z "${PDF2EPUB:-}" ] && [ "@TYPE@" = com.adobe.pdf ] && PDF2EPUB="${OLDER:-}"
if [ -z "${PDF2EPUB:-}" ]; then
  notify "PDF to EPUB" "pdf2epub is missing or out of date. Run the installer again."
  exit 1
fi
for f in "$@"; do
  name="$(basename "$f")"
  log="$("$PDF2EPUB" $FLAGS "$f" 2>&1)"
  status=$?
  book="$(printf '%s\n' "$log" | sed -n 's/^Wrote \(.*\) (.*$/\1/p' | tail -n 1)"
  book="$(basename "${book:-${name%.*}.epub}")"
  if [ $status -eq 0 ]; then
    notify "PDF to EPUB" "Done: $book"
  elif [ $status -eq 2 ]; then
    notify "PDF to EPUB" "Done with warnings: $book"
  else
    notify "PDF to EPUB" "Could not convert $name: $(printf '%s' "$log" | tail -n 1)"
  fi
done
SH

xml_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
ESCAPED="$(printf '%s' "$SCRIPT" | sed -e "s/@NEEDS@/$needs/" -e "s/@TYPE@/$uti/" | xml_escape)"

cat > "$wf/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>NSServices</key>
	<array>
		<dict>
			<key>NSBackgroundColorName</key>
			<string>background</string>
			<key>NSIconName</key>
			<string>NSActionTemplate</string>
			<key>NSMenuItem</key>
			<dict>
				<key>default</key>
				<string>$menu</string>
			</dict>
			<key>NSMessage</key>
			<string>runWorkflowAsService</string>
			<key>NSRequiredContext</key>
			<dict>
				<key>NSApplicationIdentifier</key>
				<string>com.apple.finder</string>
			</dict>
			<key>NSSendFileTypes</key>
			<array>
				<string>$uti</string>
			</array>
		</dict>
	</array>
</dict>
</plist>
PLIST

cat > "$wf/Contents/document.wflow" <<WFLOW
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>AMApplicationBuild</key>
	<string>523</string>
	<key>AMApplicationVersion</key>
	<string>2.10</string>
	<key>AMDocumentVersion</key>
	<string>2</string>
	<key>actions</key>
	<array>
		<dict>
			<key>action</key>
			<dict>
				<key>AMAccepts</key>
				<dict>
					<key>Container</key>
					<string>List</string>
					<key>Optional</key>
					<true/>
					<key>Types</key>
					<array>
						<string>com.apple.cocoa.string</string>
					</array>
				</dict>
				<key>AMActionVersion</key>
				<string>2.0.3</string>
				<key>AMApplication</key>
				<array>
					<string>Automator</string>
				</array>
				<key>AMParameterProperties</key>
				<dict>
					<key>COMMAND_STRING</key>
					<dict/>
					<key>CheckedForUserDefaultShell</key>
					<dict/>
					<key>inputMethod</key>
					<dict/>
					<key>shell</key>
					<dict/>
					<key>source</key>
					<dict/>
				</dict>
				<key>AMProvides</key>
				<dict>
					<key>Container</key>
					<string>List</string>
					<key>Types</key>
					<array>
						<string>com.apple.cocoa.string</string>
					</array>
				</dict>
				<key>ActionBundlePath</key>
				<string>/System/Library/Automator/Run Shell Script.action</string>
				<key>ActionName</key>
				<string>Run Shell Script</string>
				<key>ActionParameters</key>
				<dict>
					<key>COMMAND_STRING</key>
					<string>$ESCAPED</string>
					<key>CheckedForUserDefaultShell</key>
					<true/>
					<key>inputMethod</key>
					<integer>1</integer>
					<key>shell</key>
					<string>/bin/bash</string>
					<key>source</key>
					<string></string>
				</dict>
				<key>BundleIdentifier</key>
				<string>com.apple.RunShellScript</string>
				<key>CFBundleVersion</key>
				<string>2.0.3</string>
				<key>CanShowSelectedItemsWhenRun</key>
				<false/>
				<key>CanShowWhenRun</key>
				<true/>
				<key>Category</key>
				<array>
					<string>AMCategoryUtilities</string>
				</array>
				<key>Class Name</key>
				<string>RunShellScriptAction</string>
				<key>InputUUID</key>
				<string>5D1F7A1C-2B6E-4C0B-9F31-4C8F3B7C2A01</string>
				<key>Keywords</key>
				<array>
					<string>Shell</string>
					<string>Script</string>
					<string>Command</string>
					<string>Run</string>
					<string>Unix</string>
				</array>
				<key>OutputUUID</key>
				<string>8E2A6B3D-7C41-4F2E-A5D9-1B0C6E4F7A02</string>
				<key>UUID</key>
				<string>A3C9E5F1-4D27-4B8A-9E60-2F1D7C3B8A03</string>
				<key>UnlocalizedApplications</key>
				<array>
					<string>Automator</string>
				</array>
				<key>arguments</key>
				<dict>
					<key>0</key>
					<dict>
						<key>default value</key>
						<integer>0</integer>
						<key>name</key>
						<string>inputMethod</string>
						<key>required</key>
						<string>0</string>
						<key>type</key>
						<string>0</string>
						<key>uuid</key>
						<string>0</string>
					</dict>
					<key>1</key>
					<dict>
						<key>default value</key>
						<false/>
						<key>name</key>
						<string>CheckedForUserDefaultShell</string>
						<key>required</key>
						<string>0</string>
						<key>type</key>
						<string>0</string>
						<key>uuid</key>
						<string>1</string>
					</dict>
					<key>2</key>
					<dict>
						<key>default value</key>
						<string></string>
						<key>name</key>
						<string>source</string>
						<key>required</key>
						<string>0</string>
						<key>type</key>
						<string>0</string>
						<key>uuid</key>
						<string>2</string>
					</dict>
					<key>3</key>
					<dict>
						<key>default value</key>
						<string></string>
						<key>name</key>
						<string>COMMAND_STRING</string>
						<key>required</key>
						<string>0</string>
						<key>type</key>
						<string>0</string>
						<key>uuid</key>
						<string>3</string>
					</dict>
					<key>4</key>
					<dict>
						<key>default value</key>
						<string>/bin/sh</string>
						<key>name</key>
						<string>shell</string>
						<key>required</key>
						<string>0</string>
						<key>type</key>
						<string>0</string>
						<key>uuid</key>
						<string>4</string>
					</dict>
				</dict>
				<key>isViewVisible</key>
				<integer>1</integer>
				<key>location</key>
				<string>309.000000:305.000000</string>
				<key>nibPath</key>
				<string>/System/Library/Automator/Run Shell Script.action/Contents/Resources/Base.lproj/main.nib</string>
			</dict>
			<key>isViewVisible</key>
			<integer>1</integer>
		</dict>
	</array>
	<key>connectors</key>
	<dict/>
	<key>workflowMetaData</key>
	<dict>
		<key>applicationBundleIDsByPath</key>
		<dict/>
		<key>applicationPaths</key>
		<array/>
		<key>inputTypeIdentifier</key>
		<string>$input</string>
		<key>outputTypeIdentifier</key>
		<string>com.apple.Automator.nothing</string>
		<key>presentationMode</key>
		<integer>15</integer>
		<key>processesInput</key>
		<false/>
		<key>serviceApplicationBundleID</key>
		<string>com.apple.finder</string>
		<key>serviceApplicationPath</key>
		<string>/System/Library/CoreServices/Finder.app</string>
		<key>serviceInputTypeIdentifier</key>
		<string>$input</string>
		<key>serviceOutputTypeIdentifier</key>
		<string>com.apple.Automator.nothing</string>
		<key>serviceProcessesInput</key>
		<false/>
		<key>systemImageName</key>
		<string>NSActionTemplate</string>
		<key>useAutomaticInputType</key>
		<false/>
		<key>workflowTypeIdentifier</key>
		<string>com.apple.Automator.servicesMenu</string>
	</dict>
</dict>
</plist>
WFLOW

plutil -lint -s "$wf/Contents/Info.plist" "$wf/Contents/document.wflow"
echo "wrote $wf"
}

make_action "Convert to EPUB" com.adobe.pdf "Show a progress window"
make_action "Clean Up EPUB" org.idpf.epub-container "EPUB to clean up"
