.PHONY: package deps clean

package: deps
	rm -rf pkg *.tgz
	npx companion-module-build

deps:
	@if [ ! -d node_modules ]; then npm ci; fi

clean:
	rm -rf pkg *.tgz
