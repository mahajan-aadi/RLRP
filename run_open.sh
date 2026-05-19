#!/bin/bash
# =============================================================================
# Open-source ChampSim Simulation Script (Paper-matching config)
# =============================================================================
# Pipeline: 3-issue, L1D 32KB/4-cycle, L2C 256KB/12-cycle, LLC 2MB/26-cycle
#
# SETUP (any team member):
#   1. Clone and checkout: git clone ... && git checkout 8798bed
#   2. Edit inc/ooo_cpu.h: FETCH/DECODE/EXEC_WIDTH=3, RETIRE_WIDTH=3
#   3. Edit inc/cache.h: L1D_WAY=8, L1D_LATENCY=4, L2C_SET=512,
#                         L2C_LATENCY=12, LLC_LATENCY=26
#   4. Place policy files in replacement/ (rlr.llc_repl, etc.)
#   5. Put traces in traces_gz/ or symlink to a shared directory
#   6. Place this script in the ChampSim root directory
#
# USAGE:
#   bash run_open.sh build     (compile all policies)
#   bash run_open.sh submit    (submit all SLURM jobs)
#   bash run_open.sh parse     (parse results)
#   bash run_open.sh all       (build + submit)
# =============================================================================

# All paths relative to wherever this script lives — no hardcoded paths
CHAMPSIM_DIR="$(cd "$(dirname "$0")" && pwd)"
TRACE_DIR="${CHAMPSIM_DIR}/traces_gz"
RESULT_DIR="${CHAMPSIM_DIR}/results"

# Build parameters matching the paper's Table III
BRANCH="bimodal"
L1I_PREF="next_line"
L1D_PREF="next_line"
L2C_PREF="ip_stride"
LLC_PREF="no"
NUM_CORES=1

# Policies to evaluate
POLICIES=("rlr_plus")

# Simulation parameters (matching the paper)
WARMUP=200    # millions of instructions
SIM=1000      # millions of instructions

# Binary name pattern
bin_name() {
    echo "${BRANCH}-${L1I_PREF}-${L1D_PREF}-${L2C_PREF}-${LLC_PREF}-${1}-${NUM_CORES}core"
}

# ============================================================================
# Benchmarks and their SimPoint traces
# ============================================================================
declare -A BENCH_TRACES
#BENCH_TRACES[astar]="astar_23B astar_163B astar_313B"
#BENCH_TRACES[bzip2]="bzip2_183B bzip2_259B bzip2_281B"
#BENCH_TRACES[lbm]="lbm_94B lbm_564B lbm_1004B"
#BENCH_TRACES[leslie3d]="leslie3d_94B leslie3d_1116B leslie3d_1186B"
#BENCH_TRACES[milc]="milc_360B milc_409B milc_744B"
#BENCH_TRACES[soplex]="soplex_66B soplex_205B soplex_217B"
#BENCH_TRACES[wrf]="wrf_1212B wrf_1228B wrf_1650B"
#BENCH_TRACES[zeusmp]="zeusmp_100B zeusmp_300B zeusmp_600B"


BENCH_TRACES[soplex]="soplex_217B" #0.9
#BENCH_TRACES[soplex]="soplex_205B" #1.1
# =============================================================================
# Build all policies
# =============================================================================
build_policies() {
    echo "=== Building policy binaries ==="
    cd "${CHAMPSIM_DIR}"

    for policy in "${POLICIES[@]}"; do
        echo "Building ${policy}..."
        ./build_champsim.sh ${BRANCH} ${L1I_PREF} ${L1D_PREF} ${L2C_PREF} ${LLC_PREF} ${policy} ${NUM_CORES}

        if [ $? -eq 0 ]; then
            echo "  -> Built: bin/$(bin_name ${policy})"
        else
            echo "  -> FAILED to build ${policy}"
        fi
    done
    echo "=== Build complete ==="
}

# =============================================================================
# Submit SLURM jobs
# =============================================================================
submit_jobs() {
    echo "=== Submitting SLURM jobs ==="

    # Verify trace directory exists
    if [ ! -d "${TRACE_DIR}" ]; then
        echo "ERROR: Trace directory not found: ${TRACE_DIR}"
        echo "Create a traces_gz/ directory or symlink to one, e.g.:"
        echo "  ln -s /path/to/shared/traces_gz traces_gz"
        exit 1
    fi

    for policy in "${POLICIES[@]}"; do
        binary="${CHAMPSIM_DIR}/bin/$(bin_name ${policy})"

        if [ ! -f "$binary" ]; then
            echo "ERROR: Binary not found: $binary (run 'build' first)"
            continue
        fi

        policy_result_dir="${RESULT_DIR}/${policy}"
        mkdir -p "${policy_result_dir}"

        for bench in "${!BENCH_TRACES[@]}"; do
            traces="${BENCH_TRACES[$bench]}"

            for trace_name in $traces; do
                trace_file="${TRACE_DIR}/${trace_name}.trace.gz"

                if [ ! -f "$trace_file" ]; then
                    echo "WARNING: Trace not found: $trace_file (skipping)"
                    continue
                fi

                job_name="${policy}_${trace_name}"
                out_file="${policy_result_dir}/${trace_name}.txt"
                err_file="${policy_result_dir}/${trace_name}_err.txt"

                echo "  Submitting: ${job_name}"

                sbatch <<EOF
#!/bin/bash
#SBATCH --job-name=${job_name}
#SBATCH --output=${out_file}
#SBATCH --error=${err_file}
#SBATCH --partition=adademic
#SBATCH --qos=olympus-academic
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --time=12:00:00
#SBATCH --mem=4G
#SBATCH --mail-type=END,FAIL         # Mail Events (NONE,BEGIN,FAIL,END,ALL)
#SBATCH --mail-user=aadahajan@tamu.edu   # Replace with your email address

${binary} -warmup_instructions ${WARMUP}000000 -simulation_instructions ${SIM}000000 -traces ${trace_file}
EOF
            done
        done
    done
    echo "=== All jobs submitted ==="
}

# =============================================================================
# Parse results and show speedups
# =============================================================================
parse_results() {
    echo "=== Parsing results ==="
    echo ""

    # Collect LRU IPCs first
    declare -A LRU_IPC
    lru_dir="${RESULT_DIR}/lru"

    for bench in "${!BENCH_TRACES[@]}"; do
        traces="${BENCH_TRACES[$bench]}"
        for trace_name in $traces; do
            result_file="${lru_dir}/${trace_name}.txt"
            if [ -f "$result_file" ]; then
                # Handle both spellings: "cummulative" (CRC2) and "cumulative" (open-source)
                ipc=$(grep -E "CPU 0 cumm?ulative IPC:" "$result_file" | tail -1 | awk '{print $5}')
                if [ -n "$ipc" ]; then
                    LRU_IPC[$trace_name]="$ipc"
                fi
            fi
        done
    done

    # For each policy, compute per-trace speedup over LRU
    for policy in "${POLICIES[@]}"; do
        echo "--- ${policy} ---"
        policy_dir="${RESULT_DIR}/${policy}"

        for bench in "${!BENCH_TRACES[@]}"; do
            traces="${BENCH_TRACES[$bench]}"
            echo -n "  ${bench}: "

            for trace_name in $traces; do
                result_file="${policy_dir}/${trace_name}.txt"
                if [ -f "$result_file" ]; then
                    ipc=$(grep -E "CPU 0 cumm?ulative IPC:" "$result_file" | tail -1 | awk '{print $5}')
                    lru_ipc="${LRU_IPC[$trace_name]}"

                    if [ -n "$ipc" ] && [ -n "$lru_ipc" ]; then
                        speedup=$(echo "scale=4; ($ipc / $lru_ipc - 1) * 100" | bc 2>/dev/null)
                        echo -n "${trace_name}=${ipc} (${speedup}%) "
                    else
                        echo -n "${trace_name}=PENDING "
                    fi
                else
                    echo -n "${trace_name}=MISSING "
                fi
            done
            echo ""
        done
        echo ""
    done
}

# =============================================================================
case "$1" in
    build)   build_policies ;;
    submit)  submit_jobs ;;
    parse)   parse_results ;;
    all)     build_policies && submit_jobs ;;
    *)
        echo "Usage: $0 {build|submit|parse|all}"
        echo ""
        echo "  build   - Compile all policy binaries"
        echo "  submit  - Submit SLURM jobs for all policy x trace combos"
        echo "  parse   - Parse results and show IPC speedups over LRU"
        echo "  all     - Build + submit"
        exit 1 ;;
esac
