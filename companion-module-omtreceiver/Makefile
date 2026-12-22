NAME := companion-module-omtreceiver
VERSION := $(shell node -p "require('./package.json').version")
ARCHIVE := $(NAME)-$(VERSION).tgz

.PHONY: package deps clean

package: deps
	rm -rf pkg $(ARCHIVE)
	mkdir -p pkg
	cp -R companion src package.json node_modules pkg/
	COPYFILE_DISABLE=1 tar -czf $(ARCHIVE) pkg
	rm -rf pkg
	@echo "Created $(ARCHIVE)"

deps:
	@if [ ! -d node_modules ]; then npm ci --omit=dev; fi

clean:
	rm -rf pkg $(NAME)-*.tgz
