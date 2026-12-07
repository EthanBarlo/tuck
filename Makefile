.PHONY: app run install icon release clean

app:
	./scripts/build.sh

run: app
	-pkill -x Tuck
	open build/Tuck.app

install: app
	-pkill -x Tuck
	rm -rf /Applications/Tuck.app
	cp -R build/Tuck.app /Applications/Tuck.app
	open /Applications/Tuck.app

# Rebuilds the app icon from Resources/Tuck.icon. Needs Xcode 26.
icon:
	./scripts/make-icon.sh

# make release VERSION=1.2.0
release:
	@test -n "$(VERSION)" || (echo "usage: make release VERSION=1.2.0" >&2; exit 1)
	./scripts/release.sh $(VERSION)

clean:
	rm -rf .build build
