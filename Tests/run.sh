#!/bin/bash
# Compiles the core sources with the self-check and runs it.
set -euo pipefail
cd "$(dirname "$0")/.."
S=Sources/SparkControl
mkdir -p .build
swiftc -swift-version 5 -o .build/selfcheck Tests/main.swift $S/Transform.swift $S/Models.swift $S/Database.swift $S/Remote.swift $S/TensorFold.swift $S/VLLM.swift $S/ComfyUI.swift $S/Unsloth.swift $S/LlamaCpp.swift $S/OraVLLM.swift $S/SparkMonitor.swift $S/Benchmark.swift $S/ClientTools.swift $S/Hub.swift $S/Backup.swift $S/TapoPlug.swift $S/Transfer.swift
.build/selfcheck
