# claude-traffic: menu bar traffic lights for Claude Code sessions.
#   make install   - build, install app + launch agent, register Claude Code hooks
#   make demo      - seed fake sessions to preview the menu bar (make demo-clean to remove)
#   make uninstall - remove app, launch agent, and hook entries

# SIGN: "-" = ad-hoc (Accessibility grant resets on each rebuild). For a
# stable grant, create a self-signed Code Signing cert in Keychain Access
# and run: make install SIGN="My Cert Name"
SIGN      ?= -
APP       := ClaudeTraffic
BUNDLE    := $(APP).app
BINARY    := $(BUNDLE)/Contents/MacOS/$(APP)
INSTALLED := $(HOME)/Applications/$(BUNDLE)
AGENT     := com.mikromikko.claude-trafficlight
AGENT_DST := $(HOME)/Library/LaunchAgents/$(AGENT).plist
STATE_DIR := $(HOME)/.claude/session-status

build: $(BINARY)

$(BINARY): ClaudeTraffic.swift Info.plist
	mkdir -p $(BUNDLE)/Contents/MacOS
	cp Info.plist $(BUNDLE)/Contents/
	swiftc -O -parse-as-library ClaudeTraffic.swift -o $(BINARY)
	codesign --force --sign $(SIGN) $(BUNDLE)

install: build
	mkdir -p $(HOME)/Applications $(HOME)/Library/LaunchAgents
	rsync -a --delete $(BUNDLE)/ $(INSTALLED)/
	./install-hooks.py
	sed 's|@BINARY@|$(INSTALLED)/Contents/MacOS/$(APP)|' $(AGENT).plist.template > $(AGENT_DST)
	launchctl bootout gui/$$(id -u)/$(AGENT) 2>/dev/null || true
	sleep 1  # bootout is async; bootstrapping too early fails with EIO
	launchctl bootstrap gui/$$(id -u) $(AGENT_DST) || \
		(sleep 2 && launchctl bootstrap gui/$$(id -u) $(AGENT_DST))

# pid 1 (launchd) always passes the app's liveness check, so demo entries
# survive until demo-clean.
demo:
	mkdir -p $(STATE_DIR)
	printf '{"state":"green","cwd":"/tmp/demo-alpha","pid":1,"updated_at":%s}' $$(date +%s) > $(STATE_DIR)/demo-a.json
	printf '{"state":"yellow","cwd":"/tmp/demo-beta","pid":1,"updated_at":%s}' $$(date +%s) > $(STATE_DIR)/demo-b.json
	printf '{"state":"red","cwd":"/tmp/demo-gamma","pid":1,"updated_at":%s}' $$(date +%s) > $(STATE_DIR)/demo-c.json

demo-clean:
	rm -f $(STATE_DIR)/demo-*.json

uninstall:
	launchctl bootout gui/$$(id -u)/$(AGENT) 2>/dev/null || true
	rm -f $(AGENT_DST)
	rm -rf $(INSTALLED)
	./install-hooks.py --uninstall

clean:
	rm -rf $(BUNDLE)

.PHONY: build install demo demo-clean uninstall clean
