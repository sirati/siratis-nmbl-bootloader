use std::ffi::CString;
use std::path::Path;

use nix::sys::reboot::{RebootMode, reboot};
use nix::unistd::execve;

use nmbl_init::boot::kexec_into;
use nmbl_init::config::Config;
use nmbl_init::error::{NmblError, Result, format_chain};
use nmbl_init::generations::scan_generations;
use nmbl_init::shell::{drop_to_emergency, print_banner, print_halt_banner};
use nmbl_init::terminal::{TerminalAction, redirect_stdio_for_execve};
use nmbl_init::ui::console::{Console, LatchingConsole};
use nmbl_init::ui::{BootReporter, Decision, SessionInteraction, SkipSelector};
use nmbl_init::{log, nmbl_info, nmbl_warn};

use super::phases::run_phases_post_console;
#[cfg(feature = "stateful")]
use super::stateful::{select_default_with_stateful, select_with_stateful};

use log::NMBL_LOG_PATH;

/// Run phases 4→6 (generation discovery, UI, decision dispatch). Kept
/// separate so the call sites for `drop_to_emergency` stay obvious.
///
/// Phase 4 uses a [`BootReporter`] around `console` so the operator
/// keeps seeing the boot-status screen while we walk the profiles
/// directory. The reporter is dropped before phase 5 so the bare
/// console can be handed to `run_selector`, which swaps the App over
/// to the boot-menu screen on top of the same backend.
pub(super) async fn select_and_act(
    config: &Config,
    console: &mut dyn Console,
    key_injections: &[nmbl_init::activation::KeyInjection],
    session: &SessionInteraction,
    skip_selector: &SkipSelector,
    driver_images: &nmbl_init::imageload::DriverImagesHandle,
) -> Result<TerminalAction> {
    // In embedded-config mode the boot filesystem is only mounted by phase 3b,
    // after the early force-rescue check ran. Re-check the rescue sentinel now
    // that `/boot` is reachable, BEFORE any generation is measured or kexec'd.
    if nmbl_init::policy::sentinel_present(config) {
        nmbl_warn!("rescue sentinel present; skipping the generation boot");
        return Err(NmblError::Rescue {
            stage: "rescue-sentinel",
            source: Box::new(NmblError::Io {
                source: std::io::Error::other("the rescue sentinel requested a rescue boot"),
                context: "rescue sentinel".to_string(),
            }),
        });
    }
    nmbl_info!("phase 4: scan generations");
    let generations = {
        let mut reporter = BootReporter::new(console, "phase 4: scan generations");
        scan_generations(config, &mut reporter)?
        // reporter drops here, releasing the &mut console borrow.
    };

    // Instant-boot fast path (`boot.nmbl.instantBoot.enable`). When every
    // health condition holds AND no key was pressed anywhere before the
    // selector, skip the countdown and boot the default generation now. Any
    // early keypress (the tap OR the session latch) declines it, exactly like
    // pressing a key during the countdown. The decision is a pure predicate
    // over the gathered facts (see `nmbl_init::ui::instant_boot`).
    let instant = {
        use nmbl_init::ui::{InstantBootDecision, decide_instant_boot};
        let inputs = gather_instant_boot_inputs(config, session);
        match decide_instant_boot(inputs) {
            InstantBootDecision::BootImmediately => {
                nmbl_info!("phase 5: instant boot — booting default generation, selector skipped");
                true
            }
            InstantBootDecision::UseNormalTimer(reason) => {
                if config.general.instant_boot {
                    nmbl_info!(
                        "phase 5: instant boot declined ({}); using the normal timer",
                        reason.as_str()
                    );
                }
                false
            }
        }
    };

    // Skip-selector fast path. Set only when the operator unlocked LUKS
    // with the "Select NixOS Generation" checkbox left UNCHECKED: boot the
    // same default generation the selector's timeout would pick, without
    // rendering the picker or running its countdown. `false` (non-LUKS
    // boots, or a CHECKED submit) falls through to the normal selector.
    // Instant boot takes the SAME default-boot path (no countdown, no menu).
    #[cfg(feature = "stateful")]
    let operator_retry = match select_operator_retry(config, &generations)? {
        Some(decision) => Some(decision),
        None => select_rescue_exit_retry(config, &generations)?,
    };
    #[cfg(feature = "stateful")]
    let decision = if let Some(decision) = operator_retry {
        decision
    } else if skip_selector.get() || instant {
        nmbl_info!("phase 5: selector skipped — booting default generation");
        let default_index = resolve_default_index(config, &generations);
        select_default_with_stateful(config, &generations, default_index)?
    } else {
        // Stateful rollback gate. When the operator opted into stateful
        // storage AND state.bin is readable, `select_with_stateful`
        // decides whether to honour the TUI countdown, force-pick a
        // known-good generation, or surface an Exhausted rescue
        // condition. Otherwise it collapses to the legacy selector. The
        // resolved default index carries the operator's remembered default /
        // one-shot selection into the HonourTui countdown.
        let default_index = resolve_default_index(config, &generations);
        select_with_stateful(config, &generations, console, session, default_index).await?
    };
    #[cfg(not(feature = "stateful"))]
    let decision = if skip_selector.get() || instant {
        nmbl_info!("phase 5: selector skipped — booting default generation");
        Decision::Boot {
            generation_index: resolve_default_index(config, &generations),
            cmdline_override: None,
        }
    } else {
        nmbl_info!("phase 5: TUI generation selector");
        let default_index = resolve_default_index(config, &generations);
        nmbl_init::ui::run_selector_with_default(
            config,
            &generations,
            console,
            default_index,
            session,
        )
        .await?
    };

    match decision {
        Decision::Boot {
            generation_index,
            cmdline_override,
        } => {
            let Some(target) = generations.get(generation_index) else {
                return Err(NmblError::ConfigInvalid {
                    reason: format!(
                        "selector returned index {generation_index} but only {} generations",
                        generations.len()
                    ),
                    context: "decision dispatch".to_string(),
                });
            };
            // A one-shot selection fires exactly once: now that this boot has
            // committed to a generation, consume it so the next boot reverts to
            // the persistent default. Only meaningful on profile hosts (the
            // resolver is a no-op on signed-EROFS — see `resolve_default_index`).
            consume_one_shot_if_any(config);
            kexec_into(
                config,
                target,
                cmdline_override.as_deref(),
                key_injections,
                driver_images,
            )
        }
        Decision::Shell => {
            if config.paths.shell.is_none() {
                nmbl_warn!("emergency shell requested but paths.shell is unset; rebooting");
                return Ok(TerminalAction::Reboot);
            }
            Err(NmblError::Io {
                source: std::io::Error::other("operator chose emergency shell"),
                context: "TUI selector".to_string(),
            })
        }
        Decision::Reboot => {
            nmbl_info!("operator chose reboot");
            Ok(TerminalAction::Reboot)
        }
    }
}

/// Root-authenticated recovery intent bypasses only automatic selection policy.
/// Consumption and attempt persistence must succeed before reaching kexec's
/// unchanged signature gate. Never reset budgets or manufacture boot success.
#[cfg(feature = "stateful")]
fn select_operator_retry(
    config: &Config,
    generations: &[nmbl_init::generations::Generation],
) -> Result<Option<Decision>> {
    #[cfg(feature = "secure-boot")]
    if config.generation_image.as_ref().is_some_and(|g| g.enable) {
        return Ok(None);
    }
    let Some(dir) = boot_selection_state_dir(config) else {
        return Ok(None);
    };
    let available: Vec<u32> = generations.iter().map(|g| g.number).collect();
    let Some(number) =
        nmbl_init::boot_selection::take_retry(&dir, &available).map_err(|source| {
            NmblError::Io {
                source,
                context: "consuming operator retry".into(),
            }
        })?
    else {
        return Ok(None);
    };
    let index = generations
        .iter()
        .position(|g| g.number == number)
        .ok_or_else(|| NmblError::ConfigInvalid {
            reason: "retry profile missing".into(),
            context: "operator retry".into(),
        })?;
    if config.stateful.is_some() {
        let path = dir.join("state.bin");
        let mut state = nmbl_init::state::read(&path)?.ok_or_else(|| NmblError::ConfigInvalid {
            reason: "retry requires supported persistent boot state".into(),
            context: "operator retry".into(),
        })?;
        nmbl_init::state::record_operator_retry(&mut state, generations, number).ok_or_else(
            || NmblError::ConfigInvalid {
                reason: "invalid retry generation".into(),
                context: "operator retry".into(),
            },
        )?;
        nmbl_init::state::write_padded(&path, &state)?;
    }
    nmbl_info!("operator retry: generation {number}; automatic failure history preserved");
    Ok(Some(Decision::Boot {
        generation_index: index,
        cmdline_override: None,
    }))
}

/// A ready rescue permits exactly one subsequent failed-profile attempt.
#[cfg(feature = "stateful")]
fn select_rescue_exit_retry(
    config: &Config,
    generations: &[nmbl_init::generations::Generation],
) -> Result<Option<Decision>> {
    #[cfg(feature = "secure-boot")]
    if config.generation_image.as_ref().is_some_and(|g| g.enable) {
        return Ok(None);
    }
    if config.stateful.is_none() {
        return Ok(None);
    }
    let Some(dir) = boot_selection_state_dir(config) else {
        return Ok(None);
    };
    let available: Vec<u32> = generations.iter().map(|g| g.number).collect();
    let Some(number) =
        nmbl_init::state::take_rescue_exit_retry(&dir.join("state.bin"), &available)?
    else {
        return Ok(None);
    };
    let Some(index) = generations.iter().position(|g| g.number == number) else {
        return Ok(None);
    };
    nmbl_info!("rescue exit: retrying generation {number} once; failure history preserved");
    Ok(Some(Decision::Boot {
        generation_index: index,
        cmdline_override: None,
    }))
}

/// Resolve the effective default generation index for the selector, honouring
/// the operator's remembered default / one-shot ([`nmbl_init::boot_selection`])
/// on profile hosts. On signed-EROFS hosts the selection is the verified
/// `active` symlink, so this is a NO-OP there (returns the active index) — the
/// flag files are never written on EROFS and must never act as an unverified
/// selector.
pub(super) fn resolve_default_index(
    config: &Config,
    generations: &[nmbl_init::generations::Generation],
) -> usize {
    let active = nmbl_init::generations::active_generation_index(
        generations,
        &config.paths.nix_profiles_dir,
    );
    #[cfg(feature = "secure-boot")]
    if config.generation_image.as_ref().is_some_and(|g| g.enable) {
        return active;
    }
    let Some(state_dir) = boot_selection_state_dir(config) else {
        return active;
    };
    let available: Vec<u32> = generations.iter().map(|g| g.number).collect();
    let fallback = generations.get(active).map_or_else(
        || available.iter().copied().max().unwrap_or(0),
        |g| g.number,
    );
    let target =
        nmbl_init::boot_selection::resolve_default_number(&state_dir, &available, fallback);
    generations
        .iter()
        .position(|g| g.number == target)
        .unwrap_or(active)
}

/// Consume a one-shot selection once the boot commits, on profile hosts only.
fn consume_one_shot_if_any(config: &Config) {
    #[cfg(feature = "secure-boot")]
    if config.generation_image.as_ref().is_some_and(|g| g.enable) {
        return;
    }
    if let Some(state_dir) = boot_selection_state_dir(config) {
        nmbl_init::boot_selection::consume_one_shot(&state_dir);
    }
}

/// The directory the `boot-default` / `boot-once` flag files live in, resolved
/// against the writable state mount when NMBL has one (stateful hosts bind the
/// boot fs RW), else the boot mountpoint's `nmbl` subdir. `None` when neither
/// is available (embedded, non-stateful — the files are then unreachable and
/// the resolver falls back to the active profile).
fn boot_selection_state_dir(config: &Config) -> Option<std::path::PathBuf> {
    #[cfg(feature = "stateful")]
    if let Some(mp) = config.runtime_state_mountpoint.as_deref() {
        return Some(mp.join("nmbl"));
    }
    config
        .runtime_boot_mountpoint
        .as_deref()
        .map(|b| b.join("nmbl"))
}

/// Gather the facts that drive the instant-boot decision from the loaded
/// config, the early-key tap, the session latch, and (per boot mode) the
/// stateful state.bin / signed-generation selectors. Pure reads — no state is
/// mutated. See [`nmbl_init::ui::instant_boot`] for the policy.
fn gather_instant_boot_inputs(
    config: &Config,
    session: &SessionInteraction,
) -> nmbl_init::ui::InstantBootInputs {
    use nmbl_init::ui::InstantBootInputs;

    // Presence: either the early-boot tap saw a key before the console came up,
    // OR the session latch was set once the interactive console was live. Both
    // windows together span stage 0 → selector.
    let key_pressed = nmbl_init::ui::early_key_tap::key_pressed() || session.get();

    // Baseline: disabled unless the operator opted in; last-boot health starts
    // pessimistic and is proven per boot mode below.
    let mut inputs = InstantBootInputs {
        enabled: config.general.instant_boot,
        last_boot_succeeded: false,
        stateful_rollback_active: false,
        generation_rollback_active: false,
        rescue_sentinel_present: nmbl_init::policy::sentinel_present(config),
        pending_untested_generation: false,
        key_pressed_during_early_boot: key_pressed,
    };

    // A boot with neither stateful tracking nor signed-generation state cannot
    // prove the previous boot was healthy, so instant boot stays conservative
    // and only applies when at least one health source vouches for it. `mut`
    // only when a health source (feature-gated below) can set it true.
    #[cfg_attr(
        not(any(feature = "stateful", feature = "secure-boot")),
        allow(unused_mut)
    )]
    let mut health_known = false;

    #[cfg(feature = "stateful")]
    if let (Some(_stateful), Some(state_mp)) = (
        config.stateful.as_ref(),
        config.runtime_state_mountpoint.as_deref(),
    ) {
        let state_path = state_mp.join("nmbl").join("state.bin");
        if let Ok(Some(state)) = nmbl_init::state::read(&state_path) {
            health_known = true;
            inputs.last_boot_succeeded = state.last_boot_succeeded;
            // A rollback is in-flight when the last boot failed and a prior
            // attempt was recorded — `state::decide` would ForcePick an older
            // generation. Instant boot must not skip the menu in that case.
            inputs.stateful_rollback_active =
                !state.last_boot_succeeded && state.last_attempted_generation.is_some();
            // A profile installed but never proven by a successful boot gets
            // the menu and its timeout, like any other untested generation.
            let active =
                nmbl_init::generations::active_profile_generation(&config.paths.nix_profiles_dir)
                    .ok();
            if nmbl_init::state::active_is_unproven(&state, active) {
                inputs.pending_untested_generation = true;
            }
        }
    }

    // The signed-EROFS generation state, when configured, is the other health
    // source: the active generation must be `tested`, with no pending untested
    // image and no unresolved failed attempt. `generation_rollback` is set by
    // the boot_runtime state machine when it rolled an untested image back.
    #[cfg(feature = "secure-boot")]
    if let Some(policy) = config
        .generation_image
        .as_ref()
        .filter(|p| p.enable && p.tracks_state())
    {
        inputs.generation_rollback_active = config.generation_rollback;
        // Resolve the state root the same way boot_runtime did.
        let state_root = policy
            .stage1_store
            .as_ref()
            .map(|s| s.mountpoint.join(&s.relative_state_root))
            .or_else(|| {
                config.runtime_boot_mountpoint.as_deref().and_then(|boot| {
                    policy
                        .state_root
                        .strip_prefix("/boot")
                        .ok()
                        .map(|r| boot.join(r))
                })
            });
        if let Some(root) = state_root
            && let Ok(Some(health)) = nmbl_init::generation_state::inspect_health(&root)
        {
            health_known = true;
            inputs.last_boot_succeeded = health.active_is_tested;
            if health.pending_present {
                inputs.pending_untested_generation = true;
            }
            if health.attempted_unresolved {
                inputs.stateful_rollback_active = true;
            }
        }
    }

    if !health_known {
        // No trackable state at all: we cannot prove the last boot succeeded,
        // so leave `last_boot_succeeded = false`. The policy then declines
        // instant boot with `LastBootNotHealthy`, which is the safe default —
        // an operator who wants instant boot enables stateful or signed
        // generations, both of which record boot health.
        inputs.last_boot_succeeded = false;
    }

    inputs
}

/// Dispatch the final [`TerminalAction`] produced by the inner
/// layers. Single point of `execve(2)` / `reboot(2)` / `reboot
/// (RB_KEXEC)` in the entire crate — by the time control reaches
/// here every `Drop` has run via normal stack unwinding, so the
/// freshly-execve'd shell or freshly-kexec'd kernel sees a clean VT.
///
/// All four variants diverge on success; on failure they fall through
/// to [`halt_final`] which performs a final `reboot(RB_HALT_SYSTEM)`
/// (or `libc::_exit` if the kernel refuses).
#[allow(
    clippy::needless_pass_by_value,
    reason = "TerminalAction is consumed exactly once at the top of main; \
              taking by value makes the move explicit"
)]
pub(super) fn execute_terminal_action(action: TerminalAction) -> ! {
    // Persist the byte-ring transcript before the no-return syscall.
    // The byte ring lives in RAM only; once we kexec / reboot / execve
    // it is gone. Disk-flushing here means the operator's emergency
    // shell (Execve path), and the kexec-staging step in `kexec_into`
    // (Kexec path), both have a fresh on-disk snapshot to work with.
    // Failures must not block the terminal action — a missing log is
    // strictly less bad than failing to reboot a wedged system.
    let log_path = Path::new(NMBL_LOG_PATH);
    if let Some(parent) = log_path.parent() {
        // EEXIST is the expected case after the first call; any other
        // error gets surfaced by the flush_to attempt below.
        let _ = std::fs::create_dir_all(parent);
    }
    if let Err(err) = log::flush_to(log_path) {
        nmbl_warn!("failed to flush log to {}: {err}", log_path.display());
    }

    match action {
        TerminalAction::Reboot => {
            eprintln!("[nmbl] operator (or timeout) chose reboot");
            let _ = reboot(RebootMode::RB_AUTOBOOT);
            halt_final("reboot(RB_AUTOBOOT) returned; halting")
        }
        TerminalAction::HaltWithBanner { cause } => {
            print_halt_banner(&cause);
            halt_final("halt-with-banner")
        }
        TerminalAction::Execve {
            path,
            argv,
            env,
            banner,
            rescue_handoff,
        } => {
            // SEAL BACKSTOP (G10): the LAST line of defense before the
            // execve syscall hands PID 1 to a shell. An `Execve` action is
            // only ever produced AFTER a G-site seal (G4 `rescue::dispatch`
            // is the authoritative, `requireTpm`-aware seal), so this hits
            // the idempotent latch and returns instantly. If — by some
            // future refactor — an unsealed `Execve` reaches here, this
            // caps fail-closed (`require_tpm=false`: degrade-open on no-TPM,
            // but a present-but-uncappable TPM still halts). `dispatch_execve`
            // REQUIRES the witness by type, so it cannot run without a seal.
            match nmbl_init::policy::seal_secrets_blocking(false) {
                Ok(sealed) => dispatch_execve(sealed, path, argv, env, banner, rescue_handoff),
                Err(seal_err) => {
                    print_halt_banner(&seal_err.into_cause());
                    halt_final("seal-on-execve failed; halting")
                }
            }
        }
        TerminalAction::RebootIntoRescue { cause, sealed } => {
            // The untrusted-image / policy refuse terminus (R-1/R-13). By
            // the time we reach here `relock_and_refuse` has already capped
            // the lock PCR, closed every TPM-unsealed mapper, relocked LUKS,
            // and written the rescue sentinel, and the non-interactive
            // refuse countdown has run to its Enter/timeout. The `Sealed`
            // witness rode along inside the value as the type-level proof
            // that the seal happened before this terminus was built; drop it
            // here — its job (gating construction) is done.
            let _: nmbl_init::policy::Sealed = sealed;
            print_halt_banner(&cause);
            eprintln!("[nmbl] policy refuse: rebooting into rescue (sentinel set, TPM locked)");
            let _ = reboot(RebootMode::RB_AUTOBOOT);
            halt_final("reboot(RB_AUTOBOOT) returned after refuse; halting")
        }
        TerminalAction::Kexec => {
            nmbl_info!("kexec: handing off to new kernel");
            // sys::kexec::execute returns Result<Infallible>; either
            // branch surfaces an error we cannot recover from at this
            // point (the image was already loaded and mounts were
            // detached), so fall through to halt_final.
            match nmbl_init::sys::kexec::execute() {
                Ok(infallible) => match infallible {},
                Err(err) => {
                    eprintln!(
                        "[nmbl] kexec execute returned: {}",
                        format_chain(&err as &dyn std::error::Error)
                    );
                    halt_final("kexec returned; halting")
                }
            }
        }
    }
}

/// Execve arm of [`execute_terminal_action`]. Extracted to keep the
/// parent match arms short (the Execve arm alone carried 35 source
/// lines of redirect + safety comment + execve call).
fn dispatch_execve(
    sealed: nmbl_init::policy::Sealed,
    path: std::ffi::CString,
    argv: Vec<std::ffi::CString>,
    env: Vec<std::ffi::CString>,
    banner: Option<nmbl_init::terminal::EmergencyBanner>,
    rescue_handoff: bool,
) -> ! {
    // The `Sealed` witness proves the lock PCR was capped and every
    // TPM-unsealed mapper closed before this single PID1 execve waist
    // (re-audit C-1). Required by type so the execve cannot run unsealed.
    let _sealed = sealed;
    if let Some(b) = banner {
        print_banner(&b);
    }
    // Re-open /dev/console and dup2 it onto 0/1/2 so the
    // freshly-execve'd shell renders on the operator's primary
    // console (framebuffer for head, ttyS0 for serial). Every
    // boot-console `Drop` has already fired by now via normal
    // stack unwinding, so the fds we just opened are the ones
    // the shell will inherit.
    //
    // On the rescue handoff this is best-effort: the rescue
    // root's /dev may not be fully populated (the full-system
    // `/init` mounts devtmpfs itself as its first step), so a
    // failed redirect must NOT halt — the entrypoint manages
    // its own console (`exec bash < /dev/console`) and halting
    // here would strand the operator. We log and execve anyway
    // with the inherited fds. For a non-rescue execve a redirect
    // failure stays fatal: an execve into invisibility is worse
    // than halting with a banner.
    if let Err(err) = redirect_stdio_for_execve() {
        eprintln!(
            "[nmbl] cannot redirect stdio before execve: {}",
            format_chain(&err as &dyn std::error::Error)
        );
        if rescue_handoff {
            eprintln!("[nmbl] rescue: stdio redirect unavailable, proceeding with inherited fds");
        } else {
            halt_final("stdio redirect failed; halting")
        }
    }
    let argv_refs: Vec<&CString> = argv.iter().collect();
    let env_refs: Vec<&CString> = env.iter().collect();
    // execve safety: single PID1 handoff point — every console/DRM Drop has run via stack unwinding, so the framebuffer/tty is back in the state the target program expects.
    let _ = execve(&path, &argv_refs, &env_refs);
    halt_final("execve returned; halting")
}

/// Print a one-line final-fallback message and halt. Diverges via
/// `reboot(RB_HALT_SYSTEM)` on success or `libc::_exit(1)` if the
/// kernel refuses (lacking CAP_SYS_BOOT in a sandbox, not PID 1, …).
pub(super) fn halt_final(reason: &str) -> ! {
    eprintln!("[nmbl] {reason}");
    let _ = reboot(RebootMode::RB_HALT_SYSTEM);
    // SAFETY: libc::_exit is async-signal-safe and unconditionally
    // terminates the process; no crate wraps it (rustix issue #844).
    unsafe { libc::_exit(1) };
}

/// Keystone: a single self-contained async fn that IS one local
/// interactive TUI session. It owns the console for its lifetime, runs
/// the post-console phases (2b modules, 3 activations + passphrase
/// prompt, 3b mount), the generation selector (phase 4/5), and on any
/// failure drives the re-entrant emergency session through the same
/// backend. It holds no globals and takes all state by parameter, so a
/// later phase can `spawn_local` the same shape per connection. It is
/// `block_on`'d once for the local console here.
pub(super) async fn run_tui_session(
    config: &mut Config,
    console: Box<dyn Console>,
    session: &SessionInteraction,
    sender: &nmbl_init::sys::poller::LocalSender,
    driver_images: &mut nmbl_init::imageload::DriverImagesHandle,
) -> SessionOutcome {
    // Wrap the live boot console in the central interaction-latch layer
    // for the whole session. Every consumer below — the early-boot
    // reporter (phases 2b/3/3b), the generation selector, and the
    // emergency menu — polls input through this one wrapper, so the first
    // keypress anywhere (including the early boot-log window) sets the
    // shared latch and emits `UserHasInteracted`. Boxed as
    // `Box<dyn Console>` so it stands in transparently everywhere the
    // bare console used to, including the by-value hand-off into
    // `drop_to_emergency`; its Drop drops the real backend, preserving
    // the VT-restore-before-reboot ordering.
    let mut console: Box<dyn Console> = Box::new(LatchingConsole::new(console, session.clone()));
    // Shared "skip the generation selector" latch for this session. The
    // passphrase modal sets it from its checkbox; the post-phase selector
    // dispatch reads it. Default `false` (= show the selector) means a
    // boot with no passphrase prompt is completely unaffected.
    let skip_selector = SkipSelector::new();
    // Phases 2b/3/3b run here too: their syscalls (modules, cryptsetup,
    // mount) are plain synchronous calls inside this async fn, and the
    // passphrase prompt / wrong-password modal `.await` the same
    // console — no nested runtime anywhere.
    let outcome = match run_phases_post_console(
        &mut *config,
        &mut *console,
        session,
        &skip_selector,
        sender,
        driver_images,
    )
    .await
    {
        // The post-console phases may have appended staged-rerun driver images
        // to `driver_images` (#33); reborrow it as shared for the measure.
        Ok(injections) => {
            select_and_act(
                config,
                &mut *console,
                &injections,
                session,
                &skip_selector,
                driver_images,
            )
            .await
        }
        Err(err) => Err(err),
    };
    let action = match outcome {
        Ok(action) => {
            // `console` falls out of scope on return, running
            // SplashConsole/TtyConsole Drop (KD_TEXT restore, termios
            // reset) before the no-return syscall fires in main.
            action
        }
        // Wrong-password modal Reboot path: the operator already picked
        // [Reboot]; routing through the emergency menu would just ask
        // them again. Short-circuit straight to Reboot, dropping
        // `console` so its Drop restores the VT before reboot(2) fires.
        Err(NmblError::OperatorChoseReboot { .. }) => {
            drop(console);
            TerminalAction::Reboot
        }
        // Policy refuse (R-1/R-13): an untrusted image / failed gate
        // surfaced `PolicyRefused`. This is the ONE shared refuse-render
        // entry — NEVER the shell-offering emergency menu (FIX-35). The
        // security teardown (cap → close → sentinel → relock) and the
        // non-interactive countdown both happen inside `run_refuse_screen`,
        // which returns the type-gated `RebootIntoRescue` terminus. The
        // console drops on return, restoring the VT before the reboot
        // syscall fires in `execute_terminal_action`.
        Err(NmblError::PolicyRefused { cause }) => {
            let action =
                nmbl_init::policy::run_refuse_screen(config, &mut *console, *cause, sender).await;
            drop(console);
            action
        }
        // The rescue sentinel is an explicit request for rescue, not a boot
        // failure: it forces rescue independently of `rescue.automatic`.
        Err(
            err @ NmblError::Rescue {
                stage: "rescue-sentinel",
                ..
            },
        ) => {
            drop(console);
            return SessionOutcome::AutomaticRescue(err);
        }
        Err(err) => {
            // Hand the live boot console down to the emergency screen so
            // the operator keeps the same backend (splash or tty) they
            // saw during phase progress — no DRM/tty re-grab, no flicker.
            //
            // `NmblError::WrongPasswordShellExited` deliberately falls
            // through this arm so the standard emergency menu surfaces —
            // its [Retry boot from config] re-runs phase 3 and re-prompts
            // for the passphrase, which is what the operator wants after
            // a shell detour.
            // The single automatic-rescue decision: enter rescue (after this
            // runtime unwinds) or open the emergency menu on this console.
            use nmbl_init::rescue::automatic::{FailureRoute, on_boot_error};
            if on_boot_error(config, &err) == FailureRoute::Rescue {
                drop(console);
                return SessionOutcome::AutomaticRescue(err);
            }
            drop_to_emergency(console, config, err, session, sender).await
        }
    };
    SessionOutcome::Action(action)
}

/// Result of [`run_tui_session`]: a terminal action, or a boot failure that
/// [`nmbl_init::rescue::automatic`] routes into rescue. Rescue dispatch builds
/// its own runtime, so it runs after the session's runtime has unwound.
pub(super) enum SessionOutcome {
    Action(TerminalAction),
    AutomaticRescue(NmblError),
}
