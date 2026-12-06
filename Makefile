RTL := $(wildcard rtl/*.sv)

.PHONY: lint test syn-ecp5 syn-asic pnr-asic clean clean-syn

lint:
	verilator --lint-only -Wall --top-module gemm_top $(RTL)

test:
	python3 -m pytest tb/ model/ -v

syn-ecp5:
	python3 syn/ecp5/run.py

syn-asic:
	python3 syn/asic/run.py

pnr-asic:
	python3 syn/asic/pnr.py

clean:
	rm -rf sim_build tb/__pycache__ .pytest_cache tb/*.xml

# Synthesis runs take long and their reports are not kept anywhere else.
clean-syn:
	rm -rf syn/build
