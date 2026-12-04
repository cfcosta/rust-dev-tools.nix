# Pure-bash build.rs runner for Nix per-crate derivations (zero Python).
#
# Executes a compiled build.rs binary with Cargo's build-script environment,
# captures OUT_DIR into `$out/build-out`, and translates all `cargo:` /
# `cargo::` stdout directives into shell-ready files consumed directly by
# `mkCompile`, `mkTestRun`, `mkDoctestRun`, and downstream `build.rs` runs:
#   - `$out/rustc.env`            (OUT_DIR + cargo:rustc-env exports)
#   - `$out/rustc.args`           (--cfg, --check-cfg, -l, -L)
#   - `$out/rustdoc.args`         (--cfg, -l, -L)
#   - `$out/link-search.args`     (-L paths, propagated transitively to linkers)
#   - `$out/link-args.args`       (-C link-arg=... from rustc-link-arg)
#   - `$out/link-args-bins.args`  (-C link-arg=... from rustc-link-arg-bins)
#   - `$out/link-args-tests.args` (-C link-arg=... from rustc-link-arg-tests)
#   - `$out/link-args-cdylib.args`(-C link-arg=... from rustc-link-arg-cdylib)
#   - `$out/link-args-bin-<name>.args`
#   - `$out/dep-meta.env`         (DEP_<LINKS>_<KEY> exports for dependents)
set -euo pipefail

script_bin=""
manifest_dir=""
rustc=""
target=""
is_host="0"
links=""
opt_level="0"
debug_flag="false"
profile_name="release"
panic_mode="unwind"
debug_assertions="0"
linker=""
rustflags=""
out_dir=""
features=()
dep_meta_files=()

while [ $# -gt 0 ]; do
  case "$1" in
    --script-bin) script_bin="$2"; shift 2 ;;
    --manifest-dir) manifest_dir="$2"; shift 2 ;;
    --rustc) rustc="$2"; shift 2 ;;
    --target) target="$2"; shift 2 ;;
    --host) is_host="1"; shift ;;
    --links) links="$2"; shift 2 ;;
    --opt-level) opt_level="$2"; shift 2 ;;
    --debug) debug_flag="$2"; shift 2 ;;
    --profile) profile_name="$2"; shift 2 ;;
    --panic) panic_mode="$2"; shift 2 ;;
    --debug-assertions) debug_assertions="1"; shift ;;
    --linker) linker="$2"; shift 2 ;;
    --rustflags) rustflags="$2"; shift 2 ;;
    --feature) features+=("$2"); shift 2 ;;
    --dep-meta-env) dep_meta_files+=("$2"); shift 2 ;;
    --out) out_dir="$2"; shift 2 ;;
    *)
      echo "run-build-script.sh: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

mkdir -p "$out_dir/build-out"
final_build_out="$out_dir/build-out"

work_out="${NIX_BUILD_TOP:-/tmp}/rdt-build-out"
rm -rf "$work_out"
mkdir -p "$work_out"

host_triple="$("$rustc" -vV | sed -n 's/^host: //p')"
if [ -z "$host_triple" ]; then
  echo "run-build-script.sh: could not determine rustc host triple" >&2
  exit 1
fi
if [ "$is_host" = "1" ]; then
  target_triple="$host_triple"
else
  target_triple="$target"
fi

# Populate CARGO_CFG_* from `rustc --print=cfg`.
declare -A _cfg_vals=()
cfg_cmd=("$rustc" --print=cfg)
if [ "$is_host" != "1" ] && [ -n "$target_triple" ]; then
  cfg_cmd+=(--target "$target_triple")
fi
while IFS= read -r raw; do
  line="${raw#"${raw%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  [ -z "$line" ] && continue
  if [[ "$line" == *=* ]]; then
    k="${line%%=*}"
    v="${line#*=}"
    v="${v#\"}"
    v="${v%\"}"
    if [ -n "${_cfg_vals[$k]+x}" ] && [ -n "${_cfg_vals[$k]}" ]; then
      _cfg_vals[$k]="${_cfg_vals[$k]},$v"
    else
      _cfg_vals[$k]="$v"
    fi
  else
    if [ -z "${_cfg_vals[$line]+x}" ]; then
      _cfg_vals[$line]=""
    fi
  fi
done < <("${cfg_cmd[@]}")

for k in "${!_cfg_vals[@]}"; do
  env_key="CARGO_CFG_${k^^}"
  env_key="${env_key//-/_}"
  export "$env_key=${_cfg_vals[$k]}"
done

export TARGET="$target_triple"
export HOST="$host_triple"
export OPT_LEVEL="$opt_level"
export DEBUG="$debug_flag"
export PROFILE="$profile_name"
export OUT_DIR="$work_out"
export NUM_JOBS="${NIX_BUILD_CORES:-1}"
export CARGO_CFG_PANIC="$panic_mode"
if [ "$debug_assertions" = "1" ]; then
  export CARGO_CFG_DEBUG_ASSERTIONS=""
fi
if [ -n "$linker" ]; then
  export RUSTC_LINKER="$linker"
fi

if [ "${#features[@]}" -gt 0 ]; then
  feat_csv=""
  for feat in "${features[@]}"; do
    fkey="CARGO_FEATURE_${feat^^}"
    fkey="${fkey//-/_}"
    export "$fkey=1"
    if [ -n "$feat_csv" ]; then
      feat_csv="${feat_csv},${feat}"
    else
      feat_csv="$feat"
    fi
  done
  export CARGO_CFG_FEATURE="$feat_csv"
fi

# Quote-aware, injection-safe shell word splitter (no `eval`).
# Populates global array `SPLIT_WORDS`.
split_shell_words() {
  local s="$1"
  local len="${#s}"
  local i=0 ch="" cur="" in_word=0 quote=""
  SPLIT_WORDS=()
  while [ "$i" -lt "$len" ]; do
    ch="${s:$i:1}"
    i=$((i + 1))
    if [ -n "$quote" ]; then
      if [ "$quote" = "'" ]; then
        if [ "$ch" = "'" ]; then
          quote=""
        else
          cur+="$ch"
        fi
      else
        if [ "$ch" = '"' ]; then
          quote=""
        elif [ "$ch" = '\' ] && [ "$i" -lt "$len" ]; then
          local next="${s:$i:1}"
          if [ "$next" = '"' ] || [ "$next" = '\' ]; then
            cur+="$next"
            i=$((i + 1))
          else
            cur+="$ch"
          fi
        else
          cur+="$ch"
        fi
      fi
    else
      case "$ch" in
        ' ' | $'\t' | $'\n' | $'\r')
          if [ "$in_word" = "1" ]; then
            SPLIT_WORDS+=("$cur")
            cur=""
            in_word=0
          fi
          ;;
        "'" | '"')
          quote="$ch"
          in_word=1
          ;;
        '\')
          in_word=1
          if [ "$i" -lt "$len" ]; then
            cur+="${s:$i:1}"
            i=$((i + 1))
          fi
          ;;
        *)
          cur+="$ch"
          in_word=1
          ;;
      esac
    fi
  done
  if [ "$in_word" = "1" ]; then
    SPLIT_WORDS+=("$cur")
  fi
}

if [ -n "$rustflags" ]; then
  split_shell_words "$rustflags"
  encoded=""
  for tok in "${SPLIT_WORDS[@]}"; do
    if [ -n "$encoded" ]; then
      encoded="${encoded}"$'\x1f'"${tok}"
    else
      encoded="$tok"
    fi
  done
  export CARGO_ENCODED_RUSTFLAGS="$encoded"
else
  export CARGO_ENCODED_RUSTFLAGS=""
fi

for dep_env in "${dep_meta_files[@]}"; do
  if [ -f "$dep_env" ]; then
    # shellcheck disable=SC1090
    source "$dep_env"
  fi
done

if [ ! -x "$script_bin" ]; then
  echo "run-build-script.sh: build script executable not found: $script_bin" >&2
  exit 1
fi

stdout_file="${NIX_BUILD_TOP:-/tmp}/rdt-build-stdout"
rc=0
(cd "$manifest_dir" && "$script_bin") >"$stdout_file" || rc=$?
if [ "$rc" -ne 0 ]; then
  cat "$stdout_file" >&2
  exit "$rc"
fi

if [ -n "$(ls -A "$work_out")" ]; then
  cp -a "$work_out/." "$final_build_out/"
fi

: >"$out_dir/rustc.args"
: >"$out_dir/rustdoc.args"
: >"$out_dir/link-search.args"
: >"$out_dir/link-args.args"
: >"$out_dir/link-args-bins.args"
: >"$out_dir/link-args-tests.args"
: >"$out_dir/link-args-cdylib.args"
: >"$out_dir/dep-meta.env"
printf 'export OUT_DIR=%q\n' "$final_build_out" >"$out_dir/rustc.env"

links_upper="${links^^}"
links_upper="${links_upper//-/_}"

while IFS= read -r raw || [ -n "$raw" ]; do
  line="${raw#"${raw%%[![:space:]]*}"}"
  line="${line%"${line##*[![:space:]]}"}"
  if [[ "$line" == cargo::* ]]; then
    body="${line#cargo::}"
    is_new=1
  elif [[ "$line" == cargo:* ]]; then
    body="${line#cargo:}"
    is_new=0
  else
    continue
  fi

  [[ "$body" == *=* ]] || continue
  key="${body%%=*}"
  val="${body#*=}"
  val="${val//"$work_out"/"$final_build_out"}"

  case "$key" in
    rustc-cfg)
      printf '%s\n%s\n' "--cfg" "$val" >>"$out_dir/rustc.args"
      printf '%s\n%s\n' "--cfg" "$val" >>"$out_dir/rustdoc.args"
      ;;
    rustc-check-cfg)
      printf '%s\n%s\n' "--check-cfg" "$val" >>"$out_dir/rustc.args"
      ;;
    rustc-link-lib)
      printf '%s\n%s\n' "-l" "$val" >>"$out_dir/rustc.args"
      printf '%s\n%s\n' "-l" "$val" >>"$out_dir/rustdoc.args"
      ;;
    rustc-link-search)
      printf '%s\n%s\n' "-L" "$val" >>"$out_dir/rustc.args"
      printf '%s\n%s\n' "-L" "$val" >>"$out_dir/rustdoc.args"
      printf '%s\n%s\n' "-L" "$val" >>"$out_dir/link-search.args"
      ;;
    rustc-flags)
      split_shell_words "$val"
      idx=0
      nwords="${#SPLIT_WORDS[@]}"
      while [ "$idx" -lt "$nwords" ]; do
        tok="${SPLIT_WORDS[$idx]}"
        idx=$((idx + 1))
        if [ "$tok" = "-l" ] && [ "$idx" -lt "$nwords" ]; then
          arg="${SPLIT_WORDS[$idx]//"$work_out"/"$final_build_out"}"
          idx=$((idx + 1))
          printf '%s\n%s\n' "-l" "$arg" >>"$out_dir/rustc.args"
          printf '%s\n%s\n' "-l" "$arg" >>"$out_dir/rustdoc.args"
        elif [ "$tok" = "-L" ] && [ "$idx" -lt "$nwords" ]; then
          arg="${SPLIT_WORDS[$idx]//"$work_out"/"$final_build_out"}"
          idx=$((idx + 1))
          printf '%s\n%s\n' "-L" "$arg" >>"$out_dir/rustc.args"
          printf '%s\n%s\n' "-L" "$arg" >>"$out_dir/rustdoc.args"
          printf '%s\n%s\n' "-L" "$arg" >>"$out_dir/link-search.args"
        elif [[ "$tok" == -l?* ]]; then
          arg="${tok#-l}"
          arg="${arg//"$work_out"/"$final_build_out"}"
          printf '%s\n%s\n' "-l" "$arg" >>"$out_dir/rustc.args"
          printf '%s\n%s\n' "-l" "$arg" >>"$out_dir/rustdoc.args"
        elif [[ "$tok" == -L?* ]]; then
          arg="${tok#-L}"
          arg="${arg//"$work_out"/"$final_build_out"}"
          printf '%s\n%s\n' "-L" "$arg" >>"$out_dir/rustc.args"
          printf '%s\n%s\n' "-L" "$arg" >>"$out_dir/rustdoc.args"
          printf '%s\n%s\n' "-L" "$arg" >>"$out_dir/link-search.args"
        fi
      done
      ;;
    rustc-env)
      if [[ "$val" == *=* ]]; then
        ek="${val%%=*}"
        ev="${val#*=}"
        printf 'export %s=%q\n' "$ek" "$ev" >>"$out_dir/rustc.env"
      fi
      ;;
    rustc-link-arg)
      printf '%s\n%s\n' "-C" "link-arg=$val" >>"$out_dir/link-args.args"
      ;;
    rustc-link-arg-bins)
      printf '%s\n%s\n' "-C" "link-arg=$val" >>"$out_dir/link-args-bins.args"
      ;;
    rustc-link-arg-bin)
      if [[ "$val" == *=* ]]; then
        bn="${val%%=*}"
        arg="${val#*=}"
        printf '%s\n%s\n' "-C" "link-arg=$arg" >>"$out_dir/link-args-bin-${bn}.args"
      fi
      ;;
    rustc-link-arg-tests)
      printf '%s\n%s\n' "-C" "link-arg=$val" >>"$out_dir/link-args-tests.args"
      ;;
    rustc-link-arg-cdylib | rustc-cdylib-link-arg)
      printf '%s\n%s\n' "-C" "link-arg=$val" >>"$out_dir/link-args-cdylib.args"
      ;;
    error)
      if [ "$is_new" = "1" ]; then
        echo "build script error: $val" >&2
        exit 1
      fi
      ;;
    rerun-if-changed | rerun-if-env-changed | warning)
      ;;
    metadata)
      if [ "$is_new" = "1" ] && [ -n "$links_upper" ] && [[ "$val" == *=* ]]; then
        mk="${val%%=*}"
        mv="${val#*=}"
        mk_upper="${mk^^}"
        mk_upper="${mk_upper//-/_}"
        printf 'export DEP_%s_%s=%q\n' "$links_upper" "$mk_upper" "$mv" >>"$out_dir/dep-meta.env"
      fi
      ;;
    *)
      if [ "$is_new" = "0" ] && [ -n "$links_upper" ]; then
        mk_upper="${key^^}"
        mk_upper="${mk_upper//-/_}"
        printf 'export DEP_%s_%s=%q\n' "$links_upper" "$mk_upper" "$val" >>"$out_dir/dep-meta.env"
      fi
      ;;
  esac
done <"$stdout_file"
