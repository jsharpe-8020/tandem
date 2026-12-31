.PHONY: build test bench-quick bench bench-energy bench-soak install app dmg clean

build:
	swift build -c release

test: build
	swift run -c release tandem-tests

bench-quick: build
	node benchmarks/run_benchmarks.mjs --quick --no-model

bench: build
	node benchmarks/run_benchmarks.mjs

bench-energy: build
	python3 benchmarks/bench_energy.py --daemon-idle --seconds 10 --interval 2

bench-soak: build
	python3 benchmarks/mcp_soak_recovery.py

install:
	bash scripts/install.sh

app:
	bash mac/build.sh

dmg:
	bash mac/release.sh --dry-run

clean:
	swift package clean
	rm -rf .build mac/build
