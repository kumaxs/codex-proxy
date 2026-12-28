SHELL := /bin/zsh

.PHONY: test build clean

TEST_SCRIPT ?= ./tests/run.sh


test: test-menu
	@$(TEST_SCRIPT)

build:
	@$(TEST_SCRIPT) --suite build

clean:
	@rm -rf build dist

.PHONY: test-pages
PYTHON ?= python3
test-pages:
	@$(PYTHON) -m unittest discover -s tests -p test_pages_proxy.py -v

.PHONY: menu test-menu
menu:
	@/bin/zsh scripts/build-app.sh --output-dir "$(CURDIR)/dist"
test-menu:
	@/usr/bin/python3 -I -B -m unittest discover -s tests -p test_menu.py
