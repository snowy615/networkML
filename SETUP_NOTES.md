# Local Environment Setup Notes

This file documents how this clone of Planter was made to actually run end-to-end
on this machine (Ubuntu 25.10 host), including the bugs that had to be fixed and
the exact commands to reproduce a working run. None of this is upstream Planter
behavior — it's local environment archaeology.

## 1. Python virtualenv (model training / table generation / P4 code gen)

The pinned versions in `src/configs/requirements_pip3.txt` (numpy 1.19.2, torch
1.4.0, ...) don't build on Python 3.12+. Use unpinned latest versions instead:

```bash
/home/eason/.local/bin/python3.12 -m venv venv
source venv/bin/activate
pip install --upgrade pip
pip install scipy joblib pydotplus pandas xgboost matplotlib numpy \
    category_encoders packaging jsonschema scapy seaborn wget ipython tqdm \
    scikit-learn torch
```

### Code fix required: pandas positional indexing

pandas 2.x/3.x removed `Series.__getitem__(int)` falling back to positional
access. Planter's table generators used `.max()[0]` / `.min()[0]` / `.mean()[0]`
/ `.sum()[0]` all over the place (57 call sites across
`src/models/*/Type_*/table_generator.py`) to pull the first value out of a
single-column aggregation result. Fixed with:

```bash
grep -rl "\.max()\[0\]\|\.min()\[0\]\|\.mean()\[0\]\|\.sum()\[0\]" --include="*.py" src Planter.py \
  | xargs sed -i -E 's/\.max\(\)\[0\]/.max().iloc[0]/g; s/\.min\(\)\[0\]/.min().iloc[0]/g; s/\.mean\(\)\[0\]/.mean().iloc[0]/g; s/\.sum\(\)\[0\]/.sum().iloc[0]/g'
```

Already applied and committed to the working tree (not upstream).

### Reproducing the Python-only pipeline (no switch)

```bash
source venv/bin/activate
python3 Planter.py -m
# directory:  /home/eason/networkML/Data
# planter:    /home/eason/networkML
# model:      RF
# type:       EB
# dataset:    Iris
# features:   4
# testing mode: n
# trees/depth/leaves: 5 / 4 / 1000
# test the table: y
```
This trains the sklearn model, converts it to match-action table entries, and
verifies the table-based pipeline in pure Python (no P4/BMv2 needed). Stop here
(Ctrl-C, or don't answer the "architecture" prompt) if you don't need the real
switch test.

## 2. Docker image for the P4 toolchain (p4c + BMv2 + mininet)

Ubuntu 25.10 can't build p4c/BMv2/mininet from source in any reasonable time
(GCC/protobuf/grpc are all too new for what these projects pin). Instead,
`Dockerfile.planter` builds an image on top of the official `p4lang/behavioral-model`
and `p4lang/p4c` images (Ubuntu 20.04 focal based):

```bash
docker build -t planter-bmv2:latest -f Dockerfile.planter .
```

Fixes baked into the Dockerfile (see comments inline for why):
- copies the p4c compiler binaries from `p4lang/p4c` into the bmv2 image
- installs `libboost-iostreams1.71.0` / `libboost-graph1.71.0` (p4c needs them,
  weren't pulled in by the binary copy)
- builds mininet's Python **3** bindings + `mnexec` from source (the Ubuntu
  20.04 `mininet` apt package only ships Python 2 bindings)
- installs `sudo` (Planter's target scripts literally shell out to `sudo`)
- removes two stray non-namespace `google/__init__.py` and `p4/__init__.py`
  files that were shadowing `google.protobuf` and `p4.tmp` submodules living
  in a different `site-packages`/`dist-packages` directory (classic PEP 420
  namespace-package breakage from mixing pip installs across two paths)
- downgrades `protobuf` to `3.20.3` — the `p4runtime` pip package's `*_pb2.py`
  files were generated with an old protoc and reject protobuf 5.x's stricter
  runtime (`TypeError: Descriptors cannot be created directly`). Can't just set
  `PROTOCOL_BUFFERS_PYTHON_IMPLEMENTATION=python` because Planter invokes the
  control-plane script via `sudo`, which strips env vars.
- sets a known root password (`12345`) so Planter's interactive "sudo password"
  prompt can be answered non-interactively

### Running a container

Needs `--privileged --network host --pid host` because mininet creates real
network namespaces / veth pairs and needs to see (and be seen by) the real
network stack:

```bash
docker run -d --name planter-test --privileged --network host --pid host \
  -v /home/eason/networkML:/home/eason/networkML \
  -w /home/eason/networkML \
  planter-bmv2:latest sleep infinity

docker exec planter-test bash -c "service openvswitch-switch start"
```

### Running Planter all the way to a real BMv2 switch test

```bash
docker exec -i planter-test bash -c "printf '%s\n' \
  '/home/eason/networkML/Data' '/home/eason/networkML' \
  'RF' 'EB' 'Iris' '4' 'n' '5' '4' '1000' 'y' \
  'v1model' 'performance' 'bmv2' 'software' 'eth0' '12345' 'exit' \
  | timeout 150 python3 Planter.py -m"
```

The prompts in order: data dir, planter dir, model, model type, dataset,
#features, testing-mode, #trees, #depth, #leaves, test-the-table, architecture,
use-case, target device, target mode, port, sudo password, then `exit` to close
the mininet CLI. This compiles the generated P4 program, boots a mininet
topology (`h1` <-> `s1`), loads the match-action tables into the switch, and
sends real test packets through it end-to-end.

### Bug: switch always predicted class 0 (fixed)

First few runs completed "successfully" but the switch always predicted class
0 (~29% accuracy, matching the base rate — i.e. it was silently hitting the
tables' default/miss action every time). Root cause, found by running the
compiled program standalone:

```bash
docker exec planter-test bash -c \
  "cd src/targets/bmv2/software/model_test/test_environment/build && \
   simple_switch_grpc --log-console --thrift-port 9091 --device-id 5 \
   RF_performance_Iris.json -- --grpc-server-addr 0.0.0.0:50055"
# -> "You used the '--thrift-port' command-line option, but this target
#     was compiled without Thrift support."
```

`simple_switch_grpc` in the `p4lang/behavioral-model` image was built **without**
Thrift support. Planter's bmv2/software target loads table entries via the
legacy Thrift CLI (`simple_switch_CLI` piping `s1-commands.txt`), not via
P4Runtime — so with no Thrift server, every `table_add` silently failed to
connect and no entries ever loaded, while packet I/O over the data plane still
worked fine (hence no visible errors, just wrong/default predictions every
time). Plain `simple_switch` (no `_grpc` suffix) in the same image *does* have
Thrift support. Fix, applied to the checked-in Makefile templates:

```bash
sed -i 's/^BMV2_SWITCH_EXE = simple_switch_grpc/BMV2_SWITCH_EXE = simple_switch/' \
  src/targets/bmv2/software/model_test/test_environment/Makefile \
  src/targets/bmv2/compile/model_test/test_environment/Makefile
```

Also hardened `src/targets/bmv2/software/utils/run_exercise.py`
(`program_switch_cli`) to retry the Thrift connection for up to 15s before
piping in table commands, in case the server just needs more time to come up
on a loaded/virtualized host — this is a defensive belt-and-braces fix on top
of the real one above, not required once the binary itself is Thrift-enabled.

After both fixes: real switch predictions match sklearn almost exactly
(97.78% accuracy, `acc to sklearn: 1.0` on nearly every sample).

## Gotcha when debugging inside the container

`pkill -f <pattern>` matches against full command lines. If you run
`docker exec ... bash -c "pkill -9 -f run_exercise.py; ..."`, the literal
string `run_exercise.py` also appears in *that very shell's own argv*, so it
kills itself (and everything chained after `;` in the same `bash -c` never
runs, with no error output). Use the classic `pkill -f '[r]un_exercise.py'`
bracket trick to avoid self-matching.

## Cleanup

```bash
docker rm -f planter-test   # stop/remove the running container
# docker rmi planter-bmv2   # only if you want to drop the built image too
```
