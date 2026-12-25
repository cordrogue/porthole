BUILD ?= $(if $(wildcard /Volumes/Storage),/Volumes/Storage/porthole,$(CURDIR)/build)
export BUILD
ARCH ?= amd64
.PHONY: help generate test build helper ui-test testflight porthole-helper porthole-ui-test testflight-porthole
help:
	@echo 'make generate | test | build | helper | ui-test | testflight'
generate:
	xcodegen generate
test:
	cd Kit && swift test --scratch-path "$(BUILD)/kit"
	cd Linux && go vet ./... && go test ./...
build: generate
	xcodebuild -quiet -scheme Porthole -destination 'generic/platform=visionOS' -derivedDataPath "$(BUILD)/vision" CODE_SIGNING_ALLOWED=NO build
	xcodebuild -quiet -scheme Porthole -destination 'generic/platform=iOS' -derivedDataPath "$(BUILD)/phone" CODE_SIGNING_ALLOWED=NO build
helper porthole-helper:
	mkdir -p "$(BUILD)/linux-$(ARCH)"
	cd Linux && CGO_ENABLED=0 GOOS=linux GOARCH=$(ARCH) go build -trimpath -ldflags='-s -w' -o "$(BUILD)/linux-$(ARCH)/porthole" .
ui-test porthole-ui-test: generate
	xcodebuild -quiet -scheme Porthole -destination 'platform=visionOS Simulator,name=Apple Vision Pro' -derivedDataPath "$(BUILD)/vision" CODE_SIGN_IDENTITY=- test
	xcodebuild -quiet -scheme Porthole -destination 'platform=iOS Simulator,name=iPhone Duo' -derivedDataPath "$(BUILD)/phone" CODE_SIGN_IDENTITY=- test
testflight testflight-porthole:
	./testflight.sh
