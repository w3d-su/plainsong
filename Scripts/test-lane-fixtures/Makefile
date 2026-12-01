# `meet-a.b` passes only once lane `meet-b.a` has started too, so the pair proves that
# two lanes ran at the same time without a sleep deciding the result.
self = $(basename $*)
other = $(subst .,,$(suffix $*))
wait_for_other = touch started-$(self); \
	for attempt in $$(seq 1 200); do [ -e started-$(other) ] && break; sleep 0.05; done; \
	[ -e started-$(other) ] || { echo "$(self) never met $(other)"; exit 1; }

print-%:
	@echo "$* first"; echo "$* second"

fail-%:
	@echo "$* before failing"; exit 3

unterminated-%:
	@printf '%s' "$* has no final newline"

meet-%:
	@$(wait_for_other); echo "$(self) met $(other)"

chatter-%:
	@$(wait_for_other); for line in $$(seq 1 300); do echo "$(self) $$line"; done

count-%:
	@echo start >> events; sleep 0.2; echo end >> events

late-write-%:
	@echo $$$$ > sleeper-$*.tmp; mv sleeper-$*.tmp sleeper-$*.pid; sleep 2; touch finished-$*

# The sleep does not hold the lane's output open, so a reader of that output never
# waits for a sleep that outlived the lane.
hang-%:
	@echo "$* hanging"; /bin/sleep 60 > /dev/null 2>&1 & echo $$! > sleeper-$*.tmp; mv sleeper-$*.tmp sleeper-$*.pid; wait

newpg-hang-%:
	@$(PYTHON) -c 'import os, pathlib, sys, time; os.setpgid(0, 0); print(f"{sys.argv[1]} newpg", flush=True); pathlib.Path(f"sleeper-{sys.argv[1]}.tmp").write_text(str(os.getpid())); os.replace(f"sleeper-{sys.argv[1]}.tmp", f"sleeper-{sys.argv[1]}.pid"); time.sleep(60)' "$*"

stubborn-hang-%:
	@$(PYTHON) -c 'import os, pathlib, signal, sys, time; os.setpgid(0, 0); signal.signal(signal.SIGINT, signal.SIG_IGN); signal.signal(signal.SIGTERM, signal.SIG_IGN); print(f"{sys.argv[1]} stubborn", flush=True); pathlib.Path(f"sleeper-{sys.argv[1]}.tmp").write_text(str(os.getpid())); os.replace(f"sleeper-{sys.argv[1]}.tmp", f"sleeper-{sys.argv[1]}.pid"); time.sleep(60)' "$*"

signal-lane-%:
	@$(PYTHON) -c 'import os, signal, sys; print(f"{sys.argv[1]} before signal", flush=True); os.killpg(0, signal.SIGKILL)' "$*"

cleanup-%:
	@$(PYTHON) cleanup.py "$*" >/dev/null 2>&1 & wait

late-group-%:
	@$(PYTHON) cleanup.py "$*" --spawn-on-term >/dev/null 2>&1 & wait
