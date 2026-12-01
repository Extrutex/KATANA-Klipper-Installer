"""Negative ELF fixtures guard the static ARM artifact gate; no code is executed."""
import hashlib
import struct

import pytest
from scripts.verify_rust_binary import main, verify

AARCH64 = "aarch64-unknown-linux-musl"
ARMV7 = "armv7-unknown-linux-musleabihf"


def elf(target=AARCH64, segment_types=(1,), dynamic_tags=(0,), flags=None):
    wide = target == AARCH64
    header = struct.Struct("<HHIQQQIHHHHHH" if wide else "<HHIIIIIHHHHHH")
    program = struct.Struct("<IIQQQQQQ" if wide else "<IIIIIIII")
    dynamic = struct.Struct("<qQ" if wide else "<iI")
    header_size = 16 + header.size
    content_offset = header_size + len(segment_types) * program.size
    content = b"".join(dynamic.pack(tag, 0) for tag in dynamic_tags)
    ident = b"\x7fELF" + bytes((2 if wide else 1, 1, 1)) + bytes(9)
    arm_flags = 0 if wide else 0x05000400
    data = ident + header.pack(2, 183 if wide else 40, 1, 0x10000,
        header_size, 0, arm_flags if flags is None else flags,
        header_size, program.size, len(segment_types), 0, 0, 0)
    for kind in segment_types:
        values = (kind, 5, content_offset, 0x10000, 0, len(content), len(content), 4096) if wide else (
            kind, content_offset, 0x10000, 0, len(content), len(content), 5, 4096)
        data += program.pack(*values)
    return data + content


@pytest.mark.parametrize("target", [AARCH64, ARMV7])
def test_static_executable_has_expected_architecture_and_checksum(target):
    data = elf(target)
    report = verify(data, target)
    assert report["target"] == target and report["static"]
    assert report["sha256"] == hashlib.sha256(data).hexdigest()
    assert report["size_bytes"] == len(data)


@pytest.mark.parametrize("target", [AARCH64, ARMV7])
@pytest.mark.parametrize("kind,tags", [(3, (0,)), (2, (1, 0)), (2, (5,))])
def test_dynamic_loader_dependencies_and_bad_table_are_rejected(target, kind, tags):
    with pytest.raises(ValueError):
        verify(elf(target, (1, kind), tags), target)


def test_static_pie_dynamic_metadata_without_needed_libraries_is_allowed():
    assert verify(elf(AARCH64, (1, 2), (5, 0)), AARCH64)["static"]


@pytest.mark.parametrize("offset,value", [(4, 1), (5, 2), (6, 0), (16, 1), (18, 40)])
def test_wrong_class_byte_order_version_kind_and_machine_fail(offset, value):
    data = bytearray(elf())
    data[offset] = value
    with pytest.raises(ValueError):
        verify(bytes(data), AARCH64)


@pytest.mark.parametrize("flags", [0x05000200, 0x05000000, 0x04000400, 0x05000600])
def test_armv7_requires_eabi5_hard_float(flags):
    with pytest.raises(ValueError, match="hard-float"):
        verify(elf(ARMV7, flags=flags), ARMV7)


@pytest.mark.parametrize("length", [0, 4, 15, 20, 64, 80])
def test_truncated_elf_cannot_pass(length):
    with pytest.raises(ValueError):
        verify(elf()[:length], AARCH64)


def test_program_header_cannot_reference_bytes_past_end():
    data = bytearray(elf())
    struct.pack_into("<Q", data, 32, len(data) + 1)
    with pytest.raises(ValueError, match="truncated"):
        verify(bytes(data), AARCH64)


def test_elf_without_loadable_segment_fails():
    with pytest.raises(ValueError, match="loadable"):
        verify(elf(segment_types=(0,)), AARCH64)


def test_cli_rejects_missing_or_invalid_artifact(tmp_path, capsys):
    path = tmp_path / "katana"
    assert main(["--target", AARCH64, str(path)]) == 1
    path.write_bytes(b"not an ELF")
    assert main(["--target", AARCH64, str(path)]) == 1
    output = capsys.readouterr()
    assert not output.out and "verification failed" in output.err
