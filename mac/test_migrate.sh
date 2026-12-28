#!/bin/bash
#
# Safety tests for migrate.sh (Addigy to Intune and Intune to Addigy).
# Nothing here touches the real system: every absolute system path in a copy
# of migrate.sh is moved into a temp dir, system commands are stubbed on PATH
# and as shell functions, and the fake world (profiles, ADE URL, server answers)
# lives in the temp dir.
#
# Usage: bash test_migrate.sh      Exit 0 when every check passes, 1 otherwise.

if [ "$(id -u)" -eq 0 ]; then
	echo "FAIL refusing to run as root"
	exit 1
fi

MT_SRC="$(cd "$(dirname "$0")" && pwd)/migrate.sh"
if [ ! -f "$MT_SRC" ]; then
	echo "FAIL migrate.sh not found next to this test"
	exit 1
fi

MT_FAILS=0
MT_SC=setup
# The longest legitimate scenario uses about 40 sleeps, so this only stops loops
MT_SLEEP_CAP=400

base=${TMPDIR:-/tmp}
base=${base%/}
MT_T=$(mktemp -d "$base/mdm-migrate-test.XXXXXX") || exit 1
trap 'case "$MT_T" in */mdm-migrate-test.*) rm -rf "$MT_T" ;; esac' EXIT

MT_STUBS="$MT_T/stubs"
MT_CALLS="$MT_T/calls.log"
MT_LOG="$MT_T/Library/Logs/MdmFerry/com.mdmferry.migrate.log"
MT_MF="$MT_T/Library/Application Support/MdmFerry"
MT_I2A="$MT_MF/IntuneToAddigy"
MT_RC=0

mkdir -p "$MT_STUBS" "$MT_T/fixtures" "$MT_T/usr/bin" "$MT_T/usr/local/bin" "$MT_T/bin" "$MT_T/private/tmp" || exit 1

export MDM_T="$MT_T" MDM_CALLS="$MT_CALLS" MDM_APIKEY="test-key" MDM_USER="$(id -un)"

####################################
####        STUBS                ####
####################################

# Stubs that only log their name and arguments, then exit with the given code
mt_logging_stub() {
	cat >"$MT_STUBS/$1" <<EOF
#!/bin/bash
echo "$1 \$*" >>"\$MDM_CALLS"
exit $2
EOF
	chmod 755 "$MT_STUBS/$1"
}

mt_stub() {
	cat >"$MT_STUBS/$1"
	chmod 755 "$MT_STUBS/$1"
}

mt_logging_stub open 0
mt_logging_stub sudo 0
mt_logging_stub installer 1
mt_logging_stub expect 1
mt_logging_stub kill 0
mt_logging_stub killall 0
mt_logging_stub shutdown 0
mt_logging_stub launchctl 0
mt_logging_stub pgrep 1
mt_logging_stub ps 0
mt_logging_stub sleep 0
mt_logging_stub dialog 0

mt_stub scutil <<'EOF'
#!/bin/bash
echo "scutil" >>"$MDM_CALLS"
cat >/dev/null
echo "<dictionary> {"
echo "  Name : $MDM_USER"
echo "}"
EOF

mt_stub ioreg <<'EOF'
#!/bin/bash
echo "ioreg $*" >>"$MDM_CALLS"
echo '    "IOPlatformUUID" = "TEST-UUID-0001"'
EOF

mt_stub system_profiler <<'EOF'
#!/bin/bash
echo "system_profiler $*" >>"$MDM_CALLS"
echo '      Serial Number (system): C02TESTSERIAL'
EOF

mt_stub sw_vers <<'EOF'
#!/bin/bash
echo "sw_vers $*" >>"$MDM_CALLS"
echo 15.5
EOF

mt_stub fdesetup <<'EOF'
#!/bin/bash
echo "fdesetup $*" >>"$MDM_CALLS"
if [ -f "$MDM_T/state/filevault_on" ]; then
	echo "FileVault is On."
else
	echo "FileVault is Off."
fi
exit 0
EOF

mt_stub profiles <<'EOF'
#!/bin/bash
st="$MDM_T/state"
echo "profiles $*" >>"$MDM_CALLS"
case "$1" in
	list)
		if [ -f "$st/pending_removal" ]; then
			left=$(cat "$st/pending_removal")
			if [ "$left" -gt 0 ]; then
				echo $((left - 1)) >"$st/pending_removal"
			else
				rm -f "$st/pending_removal" "$st/intune_profile"
			fi
		fi
		[ -f "$st/addigy_profile" ] && echo "    com.github.addigy.mdm.mdm"
		[ -f "$st/intune_profile" ] && echo "    Microsoft.Profiles.MDM"
		;;
	show)
		url="https://example.invalid/addigy/enroll"
		if [ -f "$st/ade_wait" ] && [ "$(cat "$st/ade_wait")" -gt 0 ]; then
			echo $(( $(cat "$st/ade_wait") - 1 )) >"$st/ade_wait"
			url="https://example.invalid/intune/enroll"
		fi
		echo "Enrollment: Apple Business"
		echo "ConfigurationURL: $url"
		;;
	renew)
		if [ "$(cat "$st/renew_to" 2>/dev/null)" = intune ]; then
			touch "$st/intune_profile"
		else
			touch "$st/addigy_profile"
			if [ ! -e "$MDM_T/Library/Addigy/go-agent" ]; then
				mkdir -p "$MDM_T/Library/Addigy"
				cp "$MDM_T/fixtures/go-agent" "$MDM_T/Library/Addigy/go-agent"
			fi
		fi
		;;
esac
exit 0
EOF

mt_stub curl <<'EOF'
#!/bin/bash
st="$MDM_T/state"
hdr=""
case " $* " in
	*" --header "*) hdr=$(cat) ;;
esac
key=no
case "$hdr" in
	*"X-API-Key: $MDM_APIKEY"*) key=yes ;;
esac
url=""
for arg; do url=$arg; done
endpoint=${url##*/}
echo "curl apikey=$key $*" >>"$MDM_CALLS"
case "$endpoint" in
	unenroll)
		rm -f "$st/addigy_profile"
		echo '{"success": true}'
		;;
	delete)
		echo '{"success": true}'
		;;
	retire)
		fails=0
		[ -f "$st/retire_fail" ] && fails=$(cat "$st/retire_fail")
		if [ "$fails" -gt 0 ]; then
			echo $((fails - 1)) >"$st/retire_fail"
			echo '{"success": false}'
			exit 0
		fi
		linger=0
		[ -f "$st/retire_linger" ] && linger=$(cat "$st/retire_linger")
		if [ "$linger" -gt 0 ]; then
			echo "$linger" >"$st/pending_removal"
		else
			rm -f "$st/intune_profile"
		fi
		echo '{"success": true}'
		;;
	finish)
		if [ -f "$st/finish_down" ]; then
			exit 7
		fi
		echo '{"success": true}'
		;;
	*)
		echo '{"success": false}'
		;;
esac
exit 0
EOF

# Symlinks for the absolute paths the script calls directly (rewritten into the temp dir)
ln -s "$MT_STUBS/profiles" "$MT_T/usr/bin/profiles"
ln -s "$MT_STUBS/fdesetup" "$MT_T/usr/bin/fdesetup"
ln -s "$MT_STUBS/expect" "$MT_T/usr/bin/expect"
ln -s "$MT_STUBS/launchctl" "$MT_T/bin/launchctl"
ln -s "$MT_STUBS/dialog" "$MT_T/usr/local/bin/dialog"

cat >"$MT_T/fixtures/go-agent" <<'EOF'
#!/bin/bash
echo "go-agent $*" >>"$MDM_CALLS"
if [ "$1 $2" = "agent agentid" ]; then
	echo "AGENT-TEST-1"
fi
exit 0
EOF
chmod 755 "$MT_T/fixtures/go-agent"

cat >"$MT_T/fixtures/addigy.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict><key>Label</key><string>com.addigy.test</string></dict></plist>
EOF

export PATH="$MT_STUBS:/usr/bin:/bin"

####################################
####        COPY AND GUARD       ####
####################################

# Writes a copy of migrate.sh with the flags set and every system path moved into the temp dir
mt_make_copy() {
	local out="$MT_T/$1"
	sed -E \
		-e '/^main "\$@"$/d' \
		-e "s|^readonly API_KEY=.*|readonly API_KEY=\"$MDM_APIKEY\"|" \
		-e 's|^readonly API_URL=.*|readonly API_URL="https://example.invalid"|' \
		-e "s|^readonly OLD_MDM=.*|readonly OLD_MDM=\"$2\"|" \
		-e "s|^readonly NEW_MDM=.*|readonly NEW_MDM=\"$3\"|" \
		-e "2,\$s%(^|[^A-Za-z0-9_./])/Library%\\1$MT_T/Library%g" \
		-e "2,\$s%(^|[^A-Za-z0-9_./])/Applications%\\1$MT_T/Applications%g" \
		-e "2,\$s%(^|[^A-Za-z0-9_./])/usr/local/bin/dialog%\\1$MT_T/usr/local/bin/dialog%g" \
		-e "2,\$s%(^|[^A-Za-z0-9_./])/usr/bin/%\\1$MT_T/usr/bin/%g" \
		-e "2,\$s%(^|[^A-Za-z0-9_./])/bin/%\\1$MT_T/bin/%g" \
		-e "2,\$s%(^|[^A-Za-z0-9_./])/private/tmp%\\1$MT_T/private/tmp%g" \
		-e "2,\$s%(^|[^A-Za-z0-9_./])/dev/console%\\1$MT_T/dev/console%g" \
		"$MT_SRC" >"$out" || exit 1
}

# Prints any absolute system path left in a copy (comments, shebang, /dev/null and the
# scutil key State:/Users/ConsoleUser are not file paths and are ignored)
mt_find_leftovers() {
	sed -e "s|$MT_T|TMPROOT|g" "$1" |
		sed -e '1d' -e '/^[[:space:]]*#/d' -e 's|/dev/null||g' -e 's|State:/Users/ConsoleUser||g' |
		grep -n -E '(^|[^A-Za-z0-9_./])/(Library|Applications|usr|bin|sbin|private|dev|etc|var|tmp|Users|Volumes|System|opt)([^A-Za-z0-9_]|$)'
}

####################################
####        HARNESS              ####
####################################

mt_check() {
	local desc="$1"
	shift
	if "$@" >/dev/null 2>&1; then
		printf 'ok   %s: %s\n' "$MT_SC" "$desc"
	else
		printf 'FAIL %s: %s\n' "$MT_SC" "$desc"
		MT_FAILS=$((MT_FAILS + 1))
	fi
}

# Runs one scenario in its own subshell and folds its FAIL lines into the total
mt_scenario() {
	local out
	out=$(trap - EXIT; "$@" 2>&1)
	printf '%s\n' "$out"
	MT_FAILS=$((MT_FAILS + $(printf '%s\n' "$out" | grep -c '^FAIL')))
}

mt_reset() {
	rm -rf "$MT_T/Library" "$MT_T/Applications" "$MT_T/state" "$MT_CALLS" "$MT_T/run.out"
	mkdir -p "$MT_T/state" "$MT_T/Library/Logs" "$MT_T/Library/LaunchDaemons" "$MT_T/Library/LaunchAgents" \
		"$MT_T/Library/Application Support/Dialog/Dialog.app" "$MT_T/Library/Intune" \
		"$MT_T/Applications/Company Portal.app"
	echo 0 >"$MT_T/state/sleeps"
	echo 0 >"$MT_T/state/fake_time"
	: >"$MT_CALLS"
}

mt_fx_intune_profile() {
	touch "$MT_T/state/intune_profile"
}

mt_fx_addigy_profile() {
	touch "$MT_T/state/addigy_profile"
}

mt_fx_addigy_agent() {
	mkdir -p "$MT_T/Library/Addigy" "$MT_T/Library/LaunchDaemons" "$MT_T/Library/LaunchAgents"
	cp "$MT_T/fixtures/go-agent" "$MT_T/Library/Addigy/go-agent"
	cp "$MT_T/fixtures/addigy.plist" "$MT_T/Library/LaunchDaemons/com.addigy.agent.plist"
	cp "$MT_T/fixtures/addigy.plist" "$MT_T/Library/LaunchDaemons/com.addigy.watchdog.plist"
	cp "$MT_T/fixtures/addigy.plist" "$MT_T/Library/LaunchAgents/com.addigy.self-service.plist"
}

# Addigy-to-Intune state as left by an earlier run, in the main MdmFerry folder
mt_fx_old_a2i_state() {
	local f
	mkdir -p "$MT_MF"
	for f in migrationDone.txt rotatedFileVault.txt agentID.txt agentReported.txt promptStart.txt; do
		echo old >"$MT_MF/$f"
	done
}

# Intune to Addigy starting point: on Intune, Addigy agent folder present
mt_fx_i2a() {
	mt_fx_intune_profile
	mt_fx_addigy_agent
	mt_fx_old_a2i_state
}

# Addigy to Intune starting point: on Addigy, Intune appears after two sleeps
mt_fx_a2i() {
	mt_fx_addigy_profile
	mt_fx_addigy_agent
	echo 2 >"$MT_T/state/intune_in"
}

# Fake sleep: counts toward the cap and makes the fake Intune profile appear when due
mt_sleep() {
	local st="$MT_T/state" n
	n=$(( $(cat "$st/sleeps") + 1 ))
	echo "$n" >"$st/sleeps"
	if [ "$n" -gt "$MT_SLEEP_CAP" ]; then
		echo "sleep cap" >>"$st/cap_hit"
		exit 99
	fi
	echo $(( $(cat "$st/fake_time") + ${1:-0} )) >"$st/fake_time"
	if [ -f "$st/intune_in" ]; then
		n=$(( $(cat "$st/intune_in") - 1 ))
		if [ "$n" -le 0 ]; then
			rm -f "$st/intune_in"
			touch "$st/intune_profile"
		else
			echo "$n" >"$st/intune_in"
		fi
	fi
	return 0
}

# Overrides applied after sourcing the copy, so nothing real can run
mt_overrides() {
	sleep() { mt_sleep "$@"; }
	shutdown() { echo "shutdown $*" >>"$MDM_CALLS"; }
	launchctl() { echo "launchctl $*" >>"$MDM_CALLS"; }
	killall() { echo "killall $*" >>"$MDM_CALLS"; }
	disable_filevault() {
		echo "disable_filevault" >>"$MDM_CALLS"
		rm -f "$MT_T/state/filevault_on"
	}
}

# Runs main from a copy in a subshell; sets MT_RC
mt_run() {
	rm -f "$MT_T/state/cap_hit"
	(
		. "$MT_T/$1"
		mt_overrides
		main
	) >"$MT_T/run.out" 2>&1
	MT_RC=$?
}

# Call sequence, one token per line
mt_seq() {
	awk '
		$1 == "curl" { n = split($NF, p, "/"); print "curl:" p[n]; next }
		$1 == "profiles" { print "profiles:" $2; next }
		{ print $1 }
	' "$MT_CALLS" 2>/dev/null
}

# The calls that matter for the migration, joined on one line
mt_flow() {
	mt_seq | grep -E '^(profiles:(show|renew)|curl:(unenroll|delete|retire|finish)|shutdown)$' | paste -s -d ' ' -
}

mt_count() {
	mt_seq | grep -c -x -- "$1"
}

mt_logged() {
	grep -q -F -- "$1" "$MT_LOG"
}

mt_absent() {
	local f
	for f in "$@"; do
		if [ -e "$f" ]; then
			return 1
		fi
	done
	return 0
}

mt_present() {
	local f
	for f in "$@"; do
		if [ ! -e "$f" ]; then
			return 1
		fi
	done
	return 0
}

mt_snapshot() {
	{
		find "$MT_T/Library" "$MT_T/Applications" -path "$MT_T/Library/Logs" -prune -o -print
		find "$MT_T/Library" "$MT_T/Applications" -path "$MT_T/Library/Logs" -prune -o -type f -exec cksum {} \;
	} | sort
}

####################################
####        SETUP                ####
####################################

printf '#!/bin/bash\ncp x /Library/Planted\n' >"$MT_T/planted.sh"
mt_check "leftover check flags a planted /Library path" test -n "$(mt_find_leftovers "$MT_T/planted.sh")"

mt_make_copy i2a.sh Intune Addigy
mt_make_copy a2i.sh Addigy Intune
mt_make_copy s1-empty.sh "" ""
mt_make_copy s1-same-addigy.sh Addigy Addigy
mt_make_copy s1-same-intune.sh Intune Intune
mt_make_copy s1-unknown.sh Foo Bar
mt_make_copy s1-half.sh Addigy ""

for copy in i2a.sh a2i.sh s1-empty.sh s1-same-addigy.sh s1-same-intune.sh s1-unknown.sh s1-half.sh; do
	leftovers=$(mt_find_leftovers "$MT_T/$copy")
	if [ -n "$leftovers" ]; then
		echo "FAIL setup: $copy still has absolute system paths, aborting before any scenario runs:"
		echo "$leftovers"
		exit 1
	fi
done
echo "ok   setup: all 7 generated copies have no absolute system path outside the temp dir"

mt_check "copy i2a.sh had its system paths moved into the temp dir" test "$(grep -c -F "$MT_T/" "$MT_T/i2a.sh")" -gt 10

####################################
####        SCENARIOS            ####
####################################

# 1. Flags empty, equal or unknown: exit 7, nothing runs
s1_flags() {
	MT_SC=s1
	local pair label copy
	for pair in "empty flags|s1-empty.sh" "equal flags Addigy|s1-same-addigy.sh" "equal flags Intune|s1-same-intune.sh" "unknown flags|s1-unknown.sh" "one flag empty|s1-half.sh"; do
		label=${pair%%|*}
		copy=${pair#*|}
		mt_reset
		mt_fx_intune_profile
		mt_fx_addigy_agent
		mt_snapshot >"$MT_T/snap.before"
		mt_run "$copy"
		mt_snapshot >"$MT_T/snap.after"
		mt_check "$label: exits 7" test "$MT_RC" -eq 7
		mt_check "$label: no curl, profiles or other command ran" test ! -s "$MT_CALLS"
		mt_check "$label: no files added, changed or removed" cmp -s "$MT_T/snap.before" "$MT_T/snap.after"
		mt_check "$label: logs the flag error" mt_logged "ERROR: OLD_MDM and NEW_MDM must be Addigy and Intune"
	done
}

# 2. Intune to Addigy happy path with FileVault off
s2_i2a_happy() {
	MT_SC=s2
	mt_reset
	mt_fx_i2a
	mt_run i2a.sh
	mt_check "exits 0" test "$MT_RC" -eq 0
	mt_check "order: profiles show, retire, profiles renew, finish, shutdown" test "$(mt_flow)" = "profiles:show curl:retire profiles:renew curl:finish shutdown"
	mt_check "Intune agent folder removed" test ! -e "$MT_T/Library/Intune"
	mt_check "Company Portal removed" test ! -e "$MT_T/Applications/Company Portal.app"
	mt_check "Addigy folder with go-agent still exists" test -x "$MT_T/Library/Addigy/go-agent"
	mt_check "Addigy launchd plist unchanged" cmp -s "$MT_T/Library/LaunchDaemons/com.addigy.agent.plist" "$MT_T/fixtures/addigy.plist"
	mt_check "no command touched com.addigy" test "$(grep -c 'com\.addigy' "$MT_CALLS")" -eq 0
	mt_check "migrationDone.txt is in IntuneToAddigy" test -f "$MT_I2A/migrationDone.txt"
	mt_check "rotatedFileVault.txt is in IntuneToAddigy" test -f "$MT_I2A/rotatedFileVault.txt"
	mt_check "old Addigy-to-Intune state files are gone" mt_absent "$MT_MF/migrationDone.txt" "$MT_MF/rotatedFileVault.txt" "$MT_MF/agentID.txt" "$MT_MF/agentReported.txt" "$MT_MF/promptStart.txt"
	mt_check "every curl call sent the API key" test "$(grep -c 'curl apikey=no' "$MT_CALLS")" -eq 0
}

# 3. Not assigned to Addigy in Apple Business: waits, then proceeds once assigned
s3_ade_wait() {
	MT_SC=s3
	mt_reset
	mt_fx_i2a
	echo 2 >"$MT_T/state/ade_wait"
	mt_run i2a.sh
	mt_check "after two unassigned checks, exits 0" test "$MT_RC" -eq 0
	mt_check "retire only after the third (assigned) check" test "$(mt_flow)" = "profiles:show profiles:show profiles:show curl:retire profiles:renew curl:finish shutdown"
	mt_check "logs 'stays in Intune' twice while unassigned" test "$(grep -c 'stays in Intune' "$MT_LOG")" -eq 2

	mt_reset
	mt_fx_i2a
	echo 100000000 >"$MT_T/state/ade_wait"
	mt_run i2a.sh
	mt_check "never assigned: script still waiting when the sleep cap stops it" test "$MT_RC" -eq 99
	mt_check "never assigned: sleep cap was the stop reason" test -f "$MT_T/state/cap_hit"
	mt_check "never assigned: no retire call" test "$(mt_count curl:retire)" -eq 0
	mt_check "never assigned: Intune profile still installed" test -f "$MT_T/state/intune_profile"
}

# 4. Retire fails twice, then works; the profile lingers and retire is not sent again
s4_retire_retries() {
	MT_SC=s4
	mt_reset
	mt_fx_i2a
	echo 2 >"$MT_T/state/retire_fail"
	echo 3 >"$MT_T/state/retire_linger"
	mt_run i2a.sh
	mt_check "exits 0" test "$MT_RC" -eq 0
	mt_check "retried after each failure, then no retire while the profile lingers" test "$(mt_flow)" = "profiles:show curl:retire curl:retire curl:retire profiles:renew curl:finish shutdown"
	mt_check "two failed retire answers were logged" test "$(grep -c 'API call to retire failed' "$MT_LOG")" -eq 2
	mt_check "profile removal confirmed after the lingering polls" mt_logged "Successfully dropped Intune MDM profiles"
}

# 5. Mac enrolls back into Intune after renew: nothing removed, no agent wait
s5_enrolled_back() {
	MT_SC=s5
	mt_reset
	mt_fx_i2a
	rm -rf "$MT_T/Library/Addigy"
	echo intune >"$MT_T/state/renew_to"
	mt_run i2a.sh
	mt_check "Mac went back to Intune: warning logged" mt_logged "Mac enrolled back into Intune while waiting for Addigy"
	mt_check "Intune agent folder kept" test -d "$MT_T/Library/Intune"
	mt_check "Company Portal kept" test -d "$MT_T/Applications/Company Portal.app"
	mt_check "Intune agent removal never started" test "$(grep -c 'Removing Intune agent' "$MT_LOG")" -eq 0
	mt_check "wait_for_addigy_agent did not run" test "$(grep -c -E 'Addigy agent (did not appear|is installed)' "$MT_LOG")" -eq 0
	mt_check "no finish call" test "$(mt_count curl:finish)" -eq 0
	mt_check "no shutdown" test "$(mt_count shutdown)" -eq 0
	mt_check "gives up with exit 7 after its retries" test "$MT_RC" -eq 7
}

# 6. Restart in the middle: Intune gone, Addigy not yet there: straight to renew
s6_restart_midway() {
	MT_SC=s6
	mt_reset
	mt_fx_i2a
	rm -rf "$MT_T/Library/Intune" "$MT_T/Library/Addigy"
	rm -f "$MT_T/state/intune_profile"
	mt_run i2a.sh
	mt_check "exits 0" test "$MT_RC" -eq 0
	mt_check "no retire call" test "$(mt_count curl:retire)" -eq 0
	mt_check "goes straight to profiles renew, finish, shutdown" test "$(mt_flow)" = "profiles:renew curl:finish shutdown"
	mt_check "migrationDone.txt written" test -f "$MT_I2A/migrationDone.txt"
}

# 7. Done file present, rotatedFileVault missing (rerun): cleanup again, no retire
s7_rerun_cleanup() {
	MT_SC=s7
	mt_reset
	mt_fx_addigy_profile
	mkdir -p "$MT_I2A"
	touch "$MT_I2A/migrationDone.txt"
	rm -rf "$MT_T/Library/Intune" "$MT_T/Applications/Company Portal.app"
	mt_run i2a.sh
	mt_check "run 1: exits 0" test "$MT_RC" -eq 0
	mt_check "run 1: no retire, only finish and shutdown" test "$(mt_flow)" = "curl:finish shutdown"
	mt_check "run 1: rotatedFileVault.txt written" test -f "$MT_I2A/rotatedFileVault.txt"

	rm -f "$MT_I2A/rotatedFileVault.txt"
	: >"$MT_CALLS"
	mt_run i2a.sh
	mt_check "run 2: exits 0" test "$MT_RC" -eq 0
	mt_check "run 2: no retire, only finish and shutdown" test "$(mt_flow)" = "curl:finish shutdown"
	mt_check "run 2: rotatedFileVault.txt written" test -f "$MT_I2A/rotatedFileVault.txt"
}

# 8. Addigy to Intune happy path
s8_a2i_happy() {
	MT_SC=s8
	mt_reset
	mt_fx_a2i
	mt_run a2i.sh
	mt_check "exits 0" test "$MT_RC" -eq 0
	mt_check "order: unenroll, then delete, then shutdown" test "$(mt_flow)" = "curl:unenroll curl:delete shutdown"
	mt_check "no retire call" test "$(mt_count curl:retire)" -eq 0
	mt_check "no finish call" test "$(mt_count curl:finish)" -eq 0
	mt_check "Addigy agent folder removed" test ! -e "$MT_T/Library/Addigy"
	mt_check "Company Portal kept" test -d "$MT_T/Applications/Company Portal.app"
	mt_check "cleanup_addigy_services ran" mt_logged "Addigy services cleanup completed"
	mt_check "Addigy launchd daemons and agents removed" mt_absent "$MT_T/Library/LaunchDaemons/com.addigy.agent.plist" "$MT_T/Library/LaunchDaemons/com.addigy.watchdog.plist" "$MT_T/Library/LaunchAgents/com.addigy.self-service.plist"
	mt_check "state files in the main MdmFerry folder" mt_present "$MT_MF/migrationDone.txt" "$MT_MF/rotatedFileVault.txt" "$MT_MF/agentID.txt" "$MT_MF/agentReported.txt"
	mt_check "agentID.txt holds the agent ID" grep -q "AGENT-TEST-1" "$MT_MF/agentID.txt"
	mt_check "no IntuneToAddigy folder" mt_absent "$MT_I2A"
}

# 9. Finish endpoint down: warning logged, script still reaches shutdown
s9_finish_down() {
	MT_SC=s9
	mt_reset
	mt_fx_i2a
	touch "$MT_T/state/finish_down"
	mt_run i2a.sh
	mt_check "exits 0" test "$MT_RC" -eq 0
	mt_check "finish tried 3 times, then shutdown" test "$(mt_flow)" = "profiles:show curl:retire profiles:renew curl:finish curl:finish curl:finish shutdown"
	mt_check "warning logged" mt_logged "WARNING: Could not mark the migration finished on the server after 3 attempts"
}

# 10. Old Addigy-to-Intune state present: an Intune-to-Addigy run is not skipped
s10_old_state_not_skipped() {
	MT_SC=s10
	mt_reset
	mt_fx_i2a
	mt_check "old Addigy-to-Intune migrationDone.txt is present before the run" test -f "$MT_MF/migrationDone.txt"
	mt_run i2a.sh
	mt_check "exits 0" test "$MT_RC" -eq 0
	mt_check "migration not skipped" mt_logged "Migration not completed, starting migration process"
	mt_check "retire was sent" test "$(mt_count curl:retire)" -eq 1
	mt_check "old state files removed" mt_absent "$MT_MF/migrationDone.txt" "$MT_MF/rotatedFileVault.txt" "$MT_MF/agentID.txt" "$MT_MF/agentReported.txt" "$MT_MF/promptStart.txt"
	mt_check "IntuneToAddigy migrationDone.txt written" test -f "$MT_I2A/migrationDone.txt"
}

mt_scenario s1_flags
mt_scenario s2_i2a_happy
mt_scenario s3_ade_wait
mt_scenario s4_retire_retries
mt_scenario s5_enrolled_back
mt_scenario s6_restart_midway
mt_scenario s7_rerun_cleanup
mt_scenario s8_a2i_happy
mt_scenario s9_finish_down
mt_scenario s10_old_state_not_skipped

echo "checks failed: $MT_FAILS"
if [ "$MT_FAILS" -eq 0 ]; then
	exit 0
fi
exit 1
