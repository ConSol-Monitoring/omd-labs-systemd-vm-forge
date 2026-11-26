#!/usr/bin/env bash
# S6 - customization, interrupted creation, and identity validation.
set -euo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/common.sh"

SUBITEM=${1:-all}
. "$VER_DIR/fixtures.sh"
S6_IMAGE_PREFIX=${S6_IMAGE_PREFIX:-local/omd-s6}

P=$(v_port s6)          # 18459 for a/b/c
PD=$(v_port s6d)        # 18460

v_begin "S6-$SCEN-$DISTRO-$SUBITEM"

if [ "$SUBITEM" = "all" ] || [ "$SUBITEM" = "a" ] || [ "$SUBITEM" = "b" ]; then
    # fresh EMPTY site volumes for the a/b/c fail-fast runs (podman
    # requires the mount SOURCE to exist). T027: (1) the dirs were never
    # created here, so a/b aborted with podman rc 125 (statfs) on any
    # run; (2) a REUSED dir is not safe either - the containers run with
    # a :z label, so after a run the host dir is container-labeled and
    # carries site-owned subdirs (a uid absent on the host: the site IS
    # created before the customization fatal), and host-root rm -rf is
    # then DENIED (SELinux). Suite convention: a FRESH dir per run
    # (mktemp -d). T027 (codex 81 NOTE 3): the fresh dirs are swept at
    # teardown via a root container (best-effort - a probe failure must
    # not mask a real failure; nothing here ever `set -e`-aborts the
    # sub-item).
    d6a=$(mktemp -d "$FIXDIR/s6a.XXXXXX")
    d6b=$(mktemp -d "$FIXDIR/s6b.XXXXXX")
    d6c=$(mktemp -d "$FIXDIR/s6c.XXXXXX")
    # NOTE 2: sweep the per-run site volumes (root-side, best-effort)
    # after every exit path of the sub-item - including v_check failures
    # (v_check does not abort the script) and a v_run/v_wait_ready rc
    # under set -e.
    trap '
      for dv in "$d6a" "$d6b" "$d6c"; do
        [ -n "${dv:-}" ] || continue
        $RUNTIME run --rm -v "$dv:/w:z" "$IMAGE" \
          sh -c "find /w -mindepth 1 -maxdepth 1 -exec rm -rf {} +" >/dev/null 2>&1 || true
      done
    ' EXIT
    # (a) invalid key
    astart=$(date +%s)
    v_run omd-s6a "$IMAGE" "$P" "" -e SITENAME=badcfg -e OMDCFG_NOT_A_KEY=on \
        -v "$d6a:/omd/sites/badcfg:z"
    if v_wait_exit omd-s6a 45 1; then acode=$(v_exited_code omd-s6a 2>/dev/null || echo unknown); else acode=unknown; fi
    # NOTE 2: the advertised bound is exit 1 within 30 s - the POLL
    # allows up to 45 s, so the actual elapsed (start->dead, 1 s poll
    # granularity) is asserted <= 30 (the bound holds with margin:
    # EMPIRICAL fail-fast times are 0-4 s).
    aelapsed=$(( $(date +%s) - astart ))
    v_check "(a) invalid key OMDCFG_NOT_A_KEY ? exit 1 <=30 s (code=$acode, elapsed=${aelapsed}s)" \
        'set +e; [ '"$acode"' = 1 ] && [ '"$aelapsed"' -le 30 ]'
    # the entry persists the FATAL reason to /var/log/omd-labs/entry-fatal
    # (the log driver loses fast-exit stderr - EMPIRICAL); v_fatal reads it
    v_check "(a) fatal reason names the key; nothing half-configured left running" \
        'v_fatal omd-s6a NOT_A_KEY'
    v_teardown omd-s6a

    # (b) invalid value
    bstart=$(date +%s)
    v_run omd-s6b "$IMAGE" "$P" "" -e SITENAME=badval -e OMDCFG_MOD_GEARMAN=bogus \
        -v "$d6b:/omd/sites/badval:z"
    if v_wait_exit omd-s6b 45 1; then bcode=$(v_exited_code omd-s6b 2>/dev/null || echo unknown); else bcode=unknown; fi
    belapsed=$(( $(date +%s) - bstart ))
    v_check "(b) invalid value MOD_GEARMAN=bogus ? exit 1 <=30 s (code=$bcode, elapsed=${belapsed}s)" \
        'set +e; [ '"$bcode"' = 1 ] && [ '"$belapsed"' -le 30 ]'
    # entry-fatal file (deterministic) with log fallback via v_fatal
    v_check "(b) fatal reason names key+value" \
        'v_fatal omd-s6b GEARMAN'
    # Preserve provenance so a retry reapplies the corrected settings.
    v_check "(b) failed first creation retained its in-progress provenance (root probe)" \
        'v_vol_ls '"$d6b"' .omd-labs-init-inprogress .omd-labs-site-identity'
    # (b) RETRY with corrected input (T027 acceptance: "a retry with
    # corrected input succeeds"): it must RECOVER and the CORRECTED value
    # must actually be stored.
    v_run omd-s6b-re "$IMAGE" "$P" "" -e SITENAME=badval -e OMDCFG_MOD_GEARMAN=on \
        -v "$d6b:/omd/sites/badval:z"
    v_check "(b) retry with corrected input succeeds: site ready (recovered, corrected settings re-applied)" \
        'set +e; rt=$(v_wait_ready omd-s6b-re '"$P"' /badval/); rc=$?; echo "ready-time=${rt}s"; exit $rc'
    # grep -c (NOT -q): -q closes the pipe early -> SIGPIPE to the echo
    # writer is a RACE (EMPIRICAL: rc 141 on debian, pass on rocky)
    v_check "(b) retry log: the recovery banners (re-registered after creation completed)" \
        'set +e; l=$($RUNTIME logs omd-s6b-re 2>/dev/null | head -300); n1=$(echo "$l" | grep -c "recovering interrupted first creation of badval"); n2=$(echo "$l" | grep -c "recovery complete - resumed existing site badval"); [ "$n1" -ge 1 ] && [ "$n2" -ge 1 ]'
    v_check "(b) retry log: the corrected input WAS applied (customization applied: MOD_GEARMAN=on)" \
        'set +e; l=$($RUNTIME logs omd-s6b-re 2>/dev/null | head -300); n=$(echo "$l" | grep -c "customization applied: MOD_GEARMAN=on"); [ "$n" -ge 1 ]'
    # Verify that the
    # CORRECTED value is what is stored (omd show prints the stored value
    # on one clean line - grep -qx is exact).
    v_check "(b) retry stored MOD_GEARMAN = on (the corrected value - not the pre-fail off)" \
        "$RUNTIME exec omd-s6b-re runuser -u badval -- omd config show MOD_GEARMAN | grep -qx on"
    v_teardown omd-s6b-re
    # (teardown the failed b BEFORE the a retry - both use port $P; the
    # retry containers must not fight the failed one over the host port)
    v_teardown omd-s6b
    # (a) RETRY with corrected input (same volume shape - the provenance
    # marker present -> row 3a RECOVERY). The corrected input
    # is a VALID key/value pair; recovery re-applies it before commit.
    v_check "(a) failed first creation retained its in-progress provenance (root probe)" \
        'v_vol_ls '"$d6a"' .omd-labs-init-inprogress .omd-labs-site-identity'
    v_run omd-s6a-re "$IMAGE" "$P" "" -e SITENAME=badcfg -e OMDCFG_MOD_GEARMAN=on \
        -v "$d6a:/omd/sites/badcfg:z"
    v_check "(a) retry with corrected input succeeds: site ready (recovered, corrected settings re-applied)" \
        'set +e; rt=$(v_wait_ready omd-s6a-re '"$P"' /badcfg/); rc=$?; echo "ready-time=${rt}s"; exit $rc'
    v_check "(a) retry log: recovery banners + the corrected input was applied" \
        'set +e; l=$($RUNTIME logs omd-s6a-re 2>/dev/null | head -300); n1=$(echo "$l" | grep -c "recovering interrupted first creation of badcfg"); n2=$(echo "$l" | grep -c "customization applied: MOD_GEARMAN=on"); [ "$n1" -ge 1 ] && [ "$n2" -ge 1 ]'
    v_check "(a) retry stored MOD_GEARMAN = on (the corrected value)" \
        "$RUNTIME exec omd-s6a-re runuser -u badcfg -- omd config show MOD_GEARMAN | grep -qx on"
    v_teardown omd-s6a-re
    # (c) multi-setting PARTIAL-APPLICATION failure (codex 81: "with
    # multiple settings, earlier valid settings can have applied before
    # the later failure"). Run 1 applies TWO effective keys: MOD_GEARMAN
    # (valid - an enumerated on/off choice, stored) and GEARMAND=bogus
    # (refused by omd config set at PRE-INIT - enumerated choice, so the
    # apply loop fatals before the completion marker is committed).
    # EMPIRICAL ground truth (both probe runs): the earlier valid key IS
    # stored, the failing one is NOT, and the in-progress + identity
    # provenance is retained (the BLOCKER fix) - so the retry classifies
    # row 3a RECOVERY and re-applies the corrected pair. NOTE: a
    # GEARMAND_PORT=bogus shape would be the WRONG case - that hook
    # stores any [a-zA-Z0-9.-,:]* value, so the failure would only surface
    # at RUNTIME (naemon bind) with a committed-complete volume, and the
    # retry would classify resume (row 2) and not re-apply.
    cstart=$(date +%s)
    v_run omd-s6c "$IMAGE" "$P" "" -e SITENAME=badpart -e OMDCFG_MOD_GEARMAN=on -e OMDCFG_GEARMAND=bogus \
        -v "$d6c:/omd/sites/badpart:z"
    if v_wait_exit omd-s6c 45 1; then ccode=$(v_exited_code omd-s6c 2>/dev/null || echo unknown); else ccode=unknown; fi
    celapsed=$(( $(date +%s) - cstart ))
    v_check "(c) partial failure: exit 1 <=30 s (code=$ccode, elapsed=${celapsed}s)" \
        'set +e; [ '"$ccode"' = 1 ] && [ '"$celapsed"' -le 30 ]'
    v_check "(c) partial failure: fatal names the failing key" \
        'v_fatal omd-s6c GEARMAND'
    v_check "(c) partial failure retained the in-progress provenance (root probe)" \
        'v_vol_ls '"$d6c"' .omd-labs-init-inprogress .omd-labs-site-identity'
    # the EARLIER valid setting was stored before the later one failed
    # (partial application is real - the retry must not assume nothing
    # happened): stored MOD_GEARMAN = on, and the FAILING one is NOT bogus
    # (root probes of the stored site.conf - the capture must be non-empty)
    v_check "(c) earlier valid setting WAS applied before the later failure (stored MOD_GEARMAN on)" \
        "set +e; out=\$(v_vol_read $d6c etc/omd/site.conf 2>/dev/null | grep -E '^CONFIG_MOD_GEARMAN='); [ -n \"\$out\" ] || { echo EMPTY-CAPTURE; exit 1; }; echo \"\$out\" | grep -qx \"CONFIG_MOD_GEARMAN='on'\""
    v_check "(c) the failing setting was NOT stored (GEARMAND not 'bogus')" \
        "set +e; out=\$(v_vol_read $d6c etc/omd/site.conf 2>/dev/null | grep -E '^CONFIG_GEARMAND='); [ -n \"\$out\" ] || { echo EMPTY-CAPTURE; exit 1; }; echo \"\$out\" | grep -q \"CONFIG_GEARMAND='bogus'\" && exit 1 || exit 0"
    v_teardown omd-s6c
    v_run omd-s6c-re "$IMAGE" "$P" "" -e SITENAME=badpart -e OMDCFG_MOD_GEARMAN=on -e OMDCFG_GEARMAND=on \
        -v "$d6c:/omd/sites/badpart:z"
    v_check "(c) retry with the corrected pair: site ready (recovered)" \
        'set +e; rt=$(v_wait_ready omd-s6c-re '"$P"' /badpart/); rc=$?; echo "ready-time=${rt}s"; exit $rc'
    # both corrected keys in the applied summary (per-key - the topological
    # order between these two keys is not asserted)
    v_check "(c) retry log: recovery + both settings applied" \
        'set +e; l=$($RUNTIME logs omd-s6c-re 2>/dev/null | head -300); n1=$(echo "$l" | grep -c "recovering interrupted first creation of badpart"); n2=$(echo "$l" | grep -c "customization applied:"); n3=$(echo "$l" | grep -c "MOD_GEARMAN=on"); n4=$(echo "$l" | grep -c "GEARMAND=on"); [ "$n1" -ge 1 ] && [ "$n2" -ge 1 ] && [ "$n3" -ge 1 ] && [ "$n4" -ge 1 ]'
    v_check "(c) retry stored MOD_GEARMAN = on" \
        "$RUNTIME exec omd-s6c-re runuser -u badpart -- omd config show MOD_GEARMAN | grep -qx on"
    v_check "(c) retry stored GEARMAND = on (the corrected value)" \
        "$RUNTIME exec omd-s6c-re runuser -u badpart -- omd config show GEARMAND | grep -qx on"
    v_check "(c) retry: the corrected component is up - 4730 listener (capture non-empty first - N2)" \
        "set +e; out=\$($RUNTIME exec omd-s6c-re sh -c 'ss -ltn' 2>/dev/null); [ -n \"\$out\" ] || { echo EMPTY-SS-CAPTURE; exit 1; }; case \$out in *:4730*) exit 0;; esac; exit 1"
    v_teardown omd-s6c-re
fi

if [ "$SUBITEM" = "all" ] || [ "$SUBITEM" = "d" ]; then
    # (d) interrupted-creation recovery matrix (T2b - D6 row 3a)
    # DEBATE 60 F1/F3 REWORK: the fixtures carry the in-progress marker
    # LAST + the recorded identity + REAL (per-site golden) trees for the
    # variants that reach an omd call; the per-variant EXPECTED outcome is
    # encoded below (no blanket "any exit 1 acceptable"); the
    # irreconcilable variant asserts the precise fatal reason + a
    # no-mutation snapshot (content sha256 AND uid/gid/mode/type metadata).
    SITE=intsite
    # no-mutation snapshot of the WHOLE volume (root probe): metadata
    # (uid:gid:mode:filetype:path) of every entry + sha256 of every file,
    # combined into one hash - catches file changes AND ownership/mode
    # changes (the old check labeled "no mutation" enforced neither)
    vol_snap() { # vol_snap <dir> -> single hash
        # DEBATE 61 N3: include the MOUNT ROOT metadata (stat /w - the old
        # -mindepth 1 let a top-dir chown/chmod escape) AND symlink targets
        # (stat %F/%n prints the link path, not the target - a retarget can
        # escape too)
        v_vol_probe "$1" '{ stat -c "%u:%g:%a:%F" /w; find /w -mindepth 1 -exec stat -c "%u:%g:%a:%F:%n" {} + 2>/dev/null; find /w -type l -exec sh -c "for f; do printf \"%s -> %s\n\" \"\$f\" \"\$(readlink \"\$f\")\"; done" _ {} + 2>/dev/null; find /w -type f -exec sha256sum {} + 2>/dev/null; } | sort' \
            | sha256sum | cut -d' ' -f1
    }
    d_expect() { # d_expect <variant> -> ready | fatal
        # design expectations; the ground-truth experiment (verify-first)
        # confirmed/adjusted these per variant - see verify/results.md
        case $1 in
            account-plus-tree|version-link|tree-only|account-only|apache-conf|fstab)
                echo ready ;;
            uid-gid-occupied) echo fatal ;;
            *) echo ready ;;
        esac
    }
    for variant in account-plus-tree version-link tree-only account-only apache-conf fstab; do
        d=$(fx_d6_interrupted "$SITE" "$variant")
        cname="omd-s6d-$variant"
        # precondition (debate 60 F1): the fixture GENUINELY carries the
        # in-progress marker before the run (the old fixtures lost it)
        v_check "(d/$variant) fixture precondition: in-progress marker present pre-run" \
            'v_vol_probe "$d" "test -e /w/.omd-labs-init-inprogress"'
        v_check "(d/$variant) fixture precondition: complete marker absent pre-run" \
            'v_vol_probe "$d" "test ! -e /w/.omd-labs-init-complete"'
        snap_before=$(vol_snap "$d")
        v_run "$cname" "$IMAGE" "$PD" "" -e SITENAME=$SITE $(v_vol "$d" /omd/sites/$SITE z)
        t=0; ready=no
        while (( t < 180 )); do
            state=$($RUNTIME inspect -f '{{.State.Status}}' "$cname" 2>/dev/null) || { ready=inspect-error; break; }
            case "$state" in exited|stopped) break;; running|created|stopping|paused) ;; *) ready=inspect-error; break;; esac
            st=$($RUNTIME exec "$cname" systemctl is-active omd-ready 2>/dev/null || echo unknown)
            [ "$st" = "active" ] && ready=yes && break
            sleep 3; t=$((t + 3))
        done
        code=$(v_exited_code "$cname" 2>/dev/null || echo not-exited)
        expect=$(d_expect "$variant")
        if [ "$expect" = "ready" ]; then
            v_check "(d/$variant) reconcilable ? recovery completes, site ready (code=$code)" \
                '[ "$ready" = "yes" ]'
            v_check "(d/$variant) omd status rc 0 (site registered + started)" \
                'set +e; '"$RUNTIME"' exec '"$cname"' omd status '"$SITE"''
            v_check "(d/$variant) complete marker written after recovery (root probe)" \
                'v_vol_ls "$d" .omd-labs-init-complete'
            v_check "(d/$variant) in-progress marker removed (root probe)" \
                'v_vol_probe "$d" "test ! -e /w/.omd-labs-init-inprogress"'
        else
            v_check "(d/$variant) irreconcilable ? actionable exit 1 (code=$code)" \
                '[ "$code" = "1" ]'
            v_check "(d/$variant) fatal reason: uid occupied by a different account" \
                'v_fatal "$cname" "occupied by a different account"'
            snap_after=$(vol_snap "$d")
            v_check "(d/$variant) no mutation (content + metadata snapshot identical)" \
                '[ -n "$snap_after" ] && [ "$snap_after" = "$snap_before" ]'
        fi
        v_note "(d/$variant) outcome: expect=$expect ready=$ready code=$code"
        v_teardown "$cname"
    done
    # uid-gid-occupied: irreconcilable BY CONSTRUCTION (debate 60 F3) - the
    # TEST-ONLY sub-image holds a GENUINELY occupying account (uid 1234,
    # group occgrp) and the volume carries the recorded identity
    # 1234/1234 -> the recovery's account step (i) must fatal BEFORE any
    # mutation, naming the occupying account.
    d=$(fx_d6_interrupted "$SITE" uid-gid-occupied)
    DF="$FIXDIR/Dockerfile-s6d-occ"
    {
        echo "FROM $IMAGE"
        echo "RUN groupadd -g 1234 occgrp && useradd -u 1234 -g occgrp -M -s /sbin/nologin occupier"
    } >"$DF"
    $RUNTIME build -f "$DF" -t ${S6_IMAGE_PREFIX}d-occ -q . >/dev/null
    snap_before=$(vol_snap "$d")
    cname=omd-s6d-occ
    v_run "$cname" ${S6_IMAGE_PREFIX}d-occ "$PD" "" -e SITENAME=$SITE $(v_vol "$d" /omd/sites/$SITE z)
    if v_wait_exit "$cname" 90 2; then code=$(v_exited_code "$cname" 2>/dev/null || echo unknown); else code=unknown; fi
    v_check "(d/uid-gid-occupied) irreconcilable ? actionable exit 1 (code=$code)" \
        '[ "$code" = "1" ]'
    v_check "(d/uid-gid-occupied) fatal reason names the occupying account" \
        'v_fatal "$cname" "occupied by a different account"'
    snap_after=$(vol_snap "$d")
    v_check "(d/uid-gid-occupied) no mutation (content + metadata snapshot identical)" \
        '[ -n "$snap_after" ] && [ "$snap_after" = "$snap_before" ]'
    v_note "(d/uid-gid-occupied) outcome: expect=fatal ready=n/a code=$code"
    v_teardown "$cname"

    # (d-injected) failure between reconciliation and the marker commit
    # (T2b ordering invariant - T017; DEBATE 60 F1 REWORK): TEST-ONLY
    # sub-build that injects `sentinel touch + exit 1` directly BEFORE the
    # recovery path's single init-complete commit point (the stable marker
    # must match exactly once). The variant is chosen so the
    # recovery RECONCILIATION succeeds and the injected line is the only
    # failure; the check PROVES the sentinel was reached (cp from the
    # stopped container), so "reached the injected line" is asserted, not
    # assumed.
    d=$(fx_d6_interrupted "$SITE" tree-only)
    DF="$FIXDIR/Dockerfile-s6d-inj"
    {
        echo "FROM $IMAGE"
        echo 'RUN test "$(grep -Fxc "    # OMD_LABS_PRE_COMMIT_RECOVERY" /usr/local/bin/omd-labs-entry)" -eq 1'
        echo "RUN sed -i '/^    # OMD_LABS_PRE_COMMIT_RECOVERY$/a mkdir -p /var/log/omd-labs 2>/dev/null; touch /var/log/omd-labs/.d-inj-sentinel 2>/dev/null; exit 1   # TEST-ONLY injected failure before the recovery init-complete commit' /usr/local/bin/omd-labs-entry"
    } >"$DF"
    $RUNTIME build -f "$DF" -t ${S6_IMAGE_PREFIX}d-inj -q . >/dev/null
    cname=omd-s6d-inj
    v_run "$cname" ${S6_IMAGE_PREFIX}d-inj "$PD" "" -e SITENAME=$SITE $(v_vol "$d" /omd/sites/$SITE z)
    if v_wait_exit "$cname" 180 2; then code=$(v_exited_code "$cname" 2>/dev/null || echo unknown); else code=unknown; fi
    v_check "(d-injected) failure at the recovery commit point ? exit 1 (code=$code)" \
        '[ "$code" = "1" ]'
    v_check "(d-injected) the recovery path ran before the commit injection" \
        '_lg=$($RUNTIME logs "$cname" 2>/dev/null) || exit 1; case "$_lg" in *"recovering interrupted first creation of ${SITE}"*) ;; *) exit 1;; esac'
    rm -f "$FIXDIR/d-inj-sentinel"
    v_check "(d-injected) the injected line was REACHED (sentinel present, cp from stopped container)" \
        'set +e; '"$RUNTIME"' cp '"$cname"':/var/log/omd-labs/.d-inj-sentinel '"$FIXDIR"'/d-inj-sentinel && [ -e '"$FIXDIR"'/d-inj-sentinel ]'
    v_check "(d-injected) in-progress marker REMAINS after the failure (root probe)" \
        'v_vol_probe "$d" "test -e /w/.omd-labs-init-inprogress"'
    v_check "(d-injected) complete marker ABSENT (recovery never committed, root probe)" \
        'v_vol_probe "$d" "test ! -e /w/.omd-labs-init-complete"'
    v_teardown "$cname"
    # next boot: the NORMAL image re-enters recovery and completes
    v_run omd-s6d-inj2 "$IMAGE" "$PD" "" -e SITENAME=$SITE $(v_vol "$d" /omd/sites/$SITE z)
    v_check "(d-injected) next boot re-enters recovery, completes ready (root image)" \
        'set +e; rt=$(v_wait_ready omd-s6d-inj2 '"$PD"' /'"$SITE"'/); rc=$?; echo "ready-time=${rt}s"; exit $rc'
    v_check "(d-injected) recovery committed: complete marker + in-progress gone (root probe)" \
        'v_vol_ls "$d" .omd-labs-init-complete && v_vol_probe "$d" "test ! -e /w/.omd-labs-init-inprogress"'
    v_teardown omd-s6d-inj2
fi

if [ "$SUBITEM" = "all" ] || [ "$SUBITEM" = "f" ]; then
    d=$(mktemp -d "$FIXDIR/s6-markerless.XXXXXX")
    echo sentinel > "$d/data"
    before=$(v_vol_probe "$d" 'stat -c "%u:%g:%a" /w /w/data; sha256sum /w/data')
    cname=omd-s6f
    v_run "$cname" "$IMAGE" "$PD" "" -e SITENAME=incompsite $(v_vol "$d" /omd/sites/incompsite z)
    if v_wait_exit "$cname" 60; then fcode=$(v_exited_code "$cname"); else fcode=unknown; fi
    after=$(v_vol_probe "$d" 'stat -c "%u:%g:%a" /w /w/data; sha256sum /w/data')
    v_check "(f) populated markerless volume refused with exit 1" '[ "$fcode" = 1 ] && v_fatal "$cname" "populated but has no initialization marker"'
    v_check "(f) volume untouched" '[ -n "$before" ] && [ "$before" = "$after" ] && v_vol_probe "$d" "test \"\$(ls -A /w)\" = data"'
    v_teardown "$cname"

    d=$(mktemp -d "$FIXDIR/s6-identity-only.XXXXXX")
    echo 'uid=1234 gid=1234' > "$d/.omd-labs-site-identity"
    v_run omd-s6identity "$IMAGE" "$PD" "" -e SITENAME=identonly $(v_vol "$d" /omd/sites/identonly z)
    v_check "(f) identity-only volume creates a site" 'set +e; rt=$(v_wait_ready omd-s6identity '"$PD"' /identonly/); rc=$?; echo "ready-time=${rt}s"; exit $rc'
    v_check "(f) identity-only volume reaches completion" 'v_vol_probe "$d" "test -f /w/.omd-labs-init-complete && test -f /w/.omd-labs-site-identity"'
    v_teardown omd-s6identity
fi

if [ "$SUBITEM" = "all" ] || [ "$SUBITEM" = "g" ]; then
    # (g) identity fixtures (round-2 B2)
    # no-mutation snapshot (content sha256 AND metadata - debate 60 F3)
    g_snap() { # g_snap <dir> -> single hash
        # DEBATE 61 N3: same tightening as vol_snap (root metadata + link
        # targets)
        v_vol_probe "$1" '{ stat -c "%u:%g:%a:%F" /w; find /w -mindepth 1 -exec stat -c "%u:%g:%a:%F:%n" {} + 2>/dev/null; find /w -type l -exec sh -c "for f; do printf \"%s -> %s\n\" \"\$f\" \"\$(readlink \"\$f\")\"; done" _ {} + 2>/dev/null; find /w -type f -exec sha256sum {} + 2>/dev/null; } | sort' \
            | sha256sum | cut -d' ' -f1
    }

    d=$(fx_identity_lost lostid)
    snap_before=$(g_snap "$d")
    cname=omd-s6g2
    v_run "$cname" "$IMAGE" "$PD" "" -e SITENAME=lostid $(v_vol "$d" /omd/sites/lostid z)
    if v_wait_exit "$cname" 60; then g2code=$(v_exited_code "$cname"); else g2code=unknown; fi
    snap_after=$(g_snap "$d")
    v_check "(g2) missing identity is refused" '[ "$g2code" = 1 ] && v_fatal "$cname" "has an initialization marker but no .omd-labs-site-identity"'
    v_check "(g2) missing identity leaves volume untouched" '[ -n "$snap_before" ] && [ "$snap_after" = "$snap_before" ]'
    v_teardown "$cname"

    # g3: recorded identity HONORED. REAL tree (same reason as g2).
    # (debate 60 F5: the old check left an UNBALANCED quote in the splice
    # and a pattern that could not match `id`'s output - two plain greps
    # on uid=<N>( and gid=<N>( instead)
    d=$(fx_identity_recorded recid "$FIX_UID" "$FIX_GID")
    cname=omd-s6g3
    v_run "$cname" "$IMAGE" "$PD" "" -e SITENAME=recid $(v_vol "$d" /omd/sites/recid z)
    v_check "(g3) recorded identity honored: site starts ready" \
        'set +e; rt=$(v_wait_ready '"$cname"' '"$PD"' /recid/); rc=$?; echo "ready-time=${rt}s"; exit $rc'
    v_check "(g3) fresh-container account carries uid=$FIX_UID (id recid)" \
        '"$RUNTIME" exec '"$cname"' id recid | grep -qE "uid='"$FIX_UID"'\\("'
    v_check "(g3) fresh-container account carries primary gid=$FIX_GID (id recid)" \
        '"$RUNTIME" exec '"$cname"' id recid | grep -qE "gid='"$FIX_GID"'\\("'
    v_teardown "$cname"

    # g4 (T026 N1, codex 61): uid/gid OCCUPIED by a different account on the
    # resume path (recorded identity) ? ALL validation (uid occupied, then
    # group name) precedes ANY write - the entry's restore_registration
    # writes .omd-labs-site-identity only after validation, so a fail-fast
    # leaves the volume byte-identical. The TEST-ONLY sub-image holds a
    # GENUINELY occupying uid+group (the same pattern as the d-section's
    # uid-gid-occupied sub-image). Ground truth: /tmp/t026-f2.sh F2a.
    d=$(fx_identity_recorded occres "$FIX_UID" "$FIX_GID")
    snap_before=$(g_snap "$d")
    DF="$FIXDIR/Dockerfile-s6g-occ"
    {
        echo "FROM $IMAGE"
        echo "RUN groupadd -g $FIX_GID occgrp && useradd -u $FIX_UID -g occgrp -M -s /sbin/nologin occupier"
    } >"$DF"
    $RUNTIME build -f "$DF" -t ${S6_IMAGE_PREFIX}g-occ -q . >/dev/null
    cname=omd-s6g4
    v_run "$cname" ${S6_IMAGE_PREFIX}g-occ "$PD" "" -e SITENAME=occres $(v_vol "$d" /omd/sites/occres z)
    if v_wait_exit "$cname" 60 1; then g4code=$(v_exited_code "$cname" 2>/dev/null || echo unknown); else g4code=unknown; fi
    snap_after=$(g_snap "$d")
    v_check "(g4) occupied uid on resume ? exit 1 (code=$g4code)" \
        '[ "$g4code" = "1" ]'
    v_check "(g4) fatal names the collision (occupied uid / foreign group - F2 validation before any write)" \
        'set +e; v_fatal '"$cname"' "occupied by a different account" || v_fatal '"$cname"' "belongs to group"'
    v_check "(g4) no-mutation: volume byte-identical (identity NOT re-written, no group change - F2 ordering)" \
        '[ -n "$snap_after" ] && [ "$snap_after" = "$snap_before" ]'
    v_teardown "$cname"

    # g6 (T026 N1, codex 61): STALE in-progress marker on a persisted
    # volume (completed + marker present, identity lost) ? clean resume:
    # the stale marker is removed ONLY after validation passed (ground
    # truth: /tmp/t026-f2.sh F3a). The success-case half; the collision
    # half (marker RETAINED on fail-fast) is the g4/g5 pattern with a
    # marker - covered by the matrix, not re-asserted here to keep the
    # suite fast.
    d=$(fx_identity_recorded stalemrk "$FIX_UID" "$FIX_GID")
    v_vol_probe "$d" "touch /w/.omd-labs-init-inprogress" >/dev/null
    v_check "(g6) fixture precondition: stale in-progress marker present on a completed volume (root probe)" \
        'v_vol_probe "$d" "test -e /w/.omd-labs-init-inprogress && test -e /w/.omd-labs-init-complete"'
    cname=omd-s6g6
    v_run "$cname" "$IMAGE" "$PD" "" -e SITENAME=stalemrk $(v_vol "$d" /omd/sites/stalemrk z)
    v_check "(g6) persisted volume with stale marker ? resume ready (recorded identity)" \
        'set +e; rt=$(v_wait_ready '"$cname"' '"$PD"' /stalemrk/); rc=$?; echo "ready-time=${rt}s"; exit $rc'
    v_check "(g6) stale in-progress marker REMOVED after validation (root probe)" \
        'v_vol_probe "$d" "test ! -e /w/.omd-labs-init-inprogress"'
    v_check "(g6) log carries the deterministic removal notice" \
        'v_wait_log '"$cname"' "stale in-progress marker"'
    v_check "(g6) identity re-recorded (root probe)" \
        'v_vol_probe "$d" "grep -qx \"uid='"$FIX_UID"' gid='"$FIX_GID"'\" /w/.omd-labs-site-identity"'
    v_teardown "$cname"

    # g7 (T026, codex 75 B1): MALFORMED recorded identity (uid=abc) ? the
    # entry must fatal BEFORE any write - the restore path re-writes the
    # identity file, so a no-mutation snapshot is the contract. The
    # malformed value must NOT reach the account tools (useradd -u abc).
    d=$(fx_identity_malformed badid)
    snap_before=$(g_snap "$d")
    cname=omd-s6g7
    v_run "$cname" "$IMAGE" "$PD" "" -e SITENAME=badid $(v_vol "$d" /omd/sites/badid z)
    if v_wait_exit "$cname" 60 1; then g7code=$(v_exited_code "$cname" 2>/dev/null || echo unknown); else g7code=unknown; fi
    snap_after=$(g_snap "$d")
    v_check "(g7) malformed recorded identity ? exit 1 (code=$g7code)" \
        '[ "$g7code" = "1" ]'
    v_check "(g7) fatal names the malformed identity (no account-tool rejection)" \
        'v_fatal "$cname" "malformed recorded identity"'
    v_check "(g7) no-mutation: volume byte-identical (identity NOT re-written - F2 ordering)" \
        '[ -n "$snap_after" ] && [ "$snap_after" = "$snap_before" ]'
    v_teardown "$cname"

    # g8: a stale marker remains on an identity collision.
    d=$(fx_persisted_stale_marker staled)
    snap_before=$(g_snap "$d")
    cname=omd-s6g8
    v_run "$cname" ${S6_IMAGE_PREFIX}g-occ "$PD" "" -e SITENAME=staled $(v_vol "$d" /omd/sites/staled z)
    if v_wait_exit "$cname" 60 1; then g8code=$(v_exited_code "$cname" 2>/dev/null || echo unknown); else g8code=unknown; fi
    snap_after=$(g_snap "$d")
    v_check "(g8) stale marker + foreign gid ? exit 1 (code=$g8code)" \
        '[ "$g8code" = "1" ]'
    v_check "(g8) fatal names the collision (occupied uid / foreign group)" \
        'set +e; v_fatal '"$cname"' "occupied by a different account" || v_fatal '"$cname"' "belongs to group"'
    v_check "(g8) in-progress marker RETAINED (removed only AFTER validation - no-mutation)" \
        'v_vol_probe "$d" "test -e /w/.omd-labs-init-inprogress"'
    v_check "(g8) no-mutation: volume byte-identical" \
        '[ -n "$snap_after" ] && [ "$snap_after" = "$snap_before" ]'
    v_teardown "$cname"

    # g9 (T026, codex 75 N1): PURE GID-only foreign collision on the resume
    # path - the requested gid is taken by a FOREIGN group NAME while the
    # uid is FREE (no occupying account, no site-named group). The
    # group-name fatal must fire and leave the volume byte-identical.
    # TEST-ONLY sub-image carries the foreign group WITHOUT an occupying
    # user (the g4 occ image would trip the uid-occupied fatal first).
    # Standalone ground truth: /tmp/t026-f2.sh F2a.
    d=$(fx_identity_recorded gonly "$FIX_UID" "$FIX_GID")
    snap_before=$(g_snap "$d")
    DF="$FIXDIR/Dockerfile-s6g-occg"
    {
        echo "FROM $IMAGE"
        echo "RUN groupadd -g $FIX_GID occgrp"
    } >"$DF"
    $RUNTIME build -f "$DF" -t ${S6_IMAGE_PREFIX}g-occg -q . >/dev/null
    cname=omd-s6g9
    v_run "$cname" ${S6_IMAGE_PREFIX}g-occg "$PD" "" -e SITENAME=gonly $(v_vol "$d" /omd/sites/gonly z)
    if v_wait_exit "$cname" 60 1; then g9code=$(v_exited_code "$cname" 2>/dev/null || echo unknown); else g9code=unknown; fi
    snap_after=$(g_snap "$d")
    v_check "(g9) GID-only foreign collision on resume ? exit 1 (code=$g9code)" \
        '[ "$g9code" = "1" ]'
    v_check "(g9) fatal names the foreign group (belongs to group 'occgrp')" \
        'v_fatal '"$cname"' "belongs to group"'
    v_check "(g9) no-mutation: volume byte-identical (F2 ordering)" \
        '[ -n "$snap_after" ] && [ "$snap_after" = "$snap_before" ]'
    v_teardown "$cname"

    # g10 (T026, codex 75 N1): INVERSE collision on the resume path - a
    # group NAMED after the site exists at a DIFFERENT gid while the
    # requested gid is FREE. useradd -g would bind to the existing
    # group's gid (silent identity change); the entry must refuse BEFORE
    # any write (the identity re-write happens after validation). TEST-ONLY
    # sub-image: group named g10id at gid 1230 (the site name is g10id -
    # the group name must match it). Standalone ground truth: /tmp/t026-cx.sh
    # C3a.
    d=$(fx_identity_recorded g10id "$FIX_UID" "$FIX_GID")
    snap_before=$(g_snap "$d")
    DF="$FIXDIR/Dockerfile-s6g-invs"
    {
        echo "FROM $IMAGE"
        echo "RUN groupadd -g 1230 g10id"
    } >"$DF"
    $RUNTIME build -f "$DF" -t ${S6_IMAGE_PREFIX}g-invs -q . >/dev/null
    cname=omd-s6g10
    v_run "$cname" ${S6_IMAGE_PREFIX}g-invs "$PD" "" -e SITENAME=g10id $(v_vol "$d" /omd/sites/g10id z)
    if v_wait_exit "$cname" 60 1; then g10code=$(v_exited_code "$cname" 2>/dev/null || echo unknown); else g10code=unknown; fi
    snap_after=$(g_snap "$d")
    v_check "(g10) inverse collision (site-named group at wrong gid) ? exit 1 (code=$g10code)" \
        '[ "$g10code" = "1" ]'
    v_check "(g10) fatal names the inverse collision (exists at gid 1230)" \
        'v_fatal '"$cname"' "already exists at gid 1230"'
    v_check "(g10) no-mutation: volume byte-identical (identity NOT re-written - F2 ordering)" \
        '[ -n "$snap_after" ] && [ "$snap_after" = "$snap_before" ]'
    v_check "(g10) the ORIGINAL identity line is intact (not overwritten by the failed restore)" \
        'v_vol_probe '"$d"' "grep -qx \"uid='"$FIX_UID"' gid='"$FIX_GID"'\" /w/.omd-labs-site-identity"'
    v_teardown "$cname"
fi

v_end
