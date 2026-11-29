# Build and run AD Lab on the iPhone.
# Put your settings in a git-ignored local.mk:
#   TEAM = <signing team id>
#   DEVICE = <iPhone UDID>   (find it with: xcrun devicectl list devices)
-include local.mk
# A failed xcodebuild must stop the install (xcbeautify alone always exits 0).
SHELL = /bin/bash
.SHELLFLAGS = -o pipefail -c
# Which show's results folder `make results` copies into (the app currently bundles South Park).
SHOW ?= south-park-s28
APP = build/Build/Products/Release-iphoneos/ADLab.app

.PHONY: project build install run results label-clips narration check-device check-team
check-device:
	@test -n "$(DEVICE)" || { echo "Set DEVICE = <your iPhone's UDID> in local.mk (find it with: xcrun devicectl list devices)"; exit 1; }
check-team:
	@test -n "$(TEAM)" || { echo "Set TEAM = <your signing team id> in local.mk"; exit 1; }
project:
	xcodegen generate
build: check-device check-team project
	xcodebuild -project ADLab.xcodeproj -scheme ADLab -configuration Release \
	  -destination id=$(DEVICE) -derivedDataPath build -allowProvisioningUpdates \
	  DEVELOPMENT_TEAM=$(TEAM) build | xcbeautify
install: check-device build
	xcrun devicectl device install app --device $(DEVICE) $(APP)
run: check-device
	xcrun devicectl device process launch --device $(DEVICE) --terminate-existing com.andadapt.adlab -- -autorun $(TESTS)
results: check-device
	mkdir -p results/$(SHOW)
	for f in results.txt results.json labels.json sync_log.json sync_diag.json sync_mic.wav vault_signin.json $(foreach e,E01 E02 E03 E04 E05,$(e)_pipeline.json $(e)_voice.json); do \
	  xcrun devicectl device copy from --device $(DEVICE) --domain-type appDataContainer \
	  --domain-identifier com.andadapt.adlab --source Documents/$$f --destination results/$(SHOW)/$$f || true; done

# Copy a batch of hand-check clips (made by tools/label_clips.py) into the app's LabelClips folder.
BATCH ?= b1
label-clips:
	mkdir -p LabelClips/$(BATCH)
	cp ../../output/label_$(BATCH)_items.json LabelClips/$(BATCH)/items.json
	cp ../../output/*/label/$(BATCH)/*.mp4 LabelClips/$(BATCH)/
	@echo "$$(ls LabelClips/$(BATCH)/*.mp4 | wc -l) clips in LabelClips/$(BATCH)"

# Copy the Mac pipeline's final narration decisions into the app (Sync tab plays these).
narration:
	mkdir -p Narration
	cp ../../output/$(SHOW)/mac/E*_voice.json Narration/
	@echo "$$(ls Narration/*_voice.json | wc -l) episodes of narration timings in Narration/"
