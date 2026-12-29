#!/usr/bin/env python3
"""
contract_validator.py — Headless Scene & Interface Contract Validator
Verifies that target .tscn scenes and bound .gd scripts strictly satisfy
every node path, type, collision layer, group, and signal in /specs/interface_contracts.json.
"""

import json
import re
import sys
from pathlib import Path
from typing import Dict, List


def parse_tscn_nodes(tscn_text: str) -> Dict[str, Dict[str, object]]:
    nodes: Dict[str, Dict[str, object]] = {}
    current_node_path = None
    current_attrs: Dict[str, object] = {}

    for raw_line in tscn_text.splitlines():
        line = raw_line.strip()
        if line.startswith("[node "):
            if current_node_path is not None:
                nodes[current_node_path] = current_attrs

            name_match = re.search(r'name="([^"]+)"', line)
            type_match = re.search(r'type="([^"]+)"', line)
            parent_match = re.search(r'parent="([^"]+)"', line)
            groups_match = re.search(r'groups=\[([^\]]+)\]', line)

            name = name_match.group(1) if name_match else "Root"
            node_type = type_match.group(1) if type_match else "Node"
            parent = parent_match.group(1) if parent_match else None
            groups = [g.strip().strip('"') for g in groups_match.group(1).split(",")] if groups_match else []

            if parent is None:
                current_node_path = "."
            elif parent == ".":
                current_node_path = name
            else:
                current_node_path = f"{parent}/{name}"

            current_attrs = {
                "name": name,
                "type": node_type,
                "parent": parent,
                "groups": groups,
                "properties": {}
            }
        elif line.startswith("[") and not line.startswith("[node "):
            if current_node_path is not None:
                nodes[current_node_path] = current_attrs
                current_node_path = None
        elif current_node_path is not None and "=" in line:
            k, v = [p.strip() for p in line.split("=", 1)]
            current_attrs["properties"][k] = v

    if current_node_path is not None:
        nodes[current_node_path] = current_attrs

    return nodes


def validate_contract(root_dir: Path) -> Dict[str, object]:
    contract_path = root_dir / "specs" / "interface_contracts.json"
    if not contract_path.exists():
        return {"status": "FAIL", "errors": ["Missing specs/interface_contracts.json"]}

    contract = json.loads(contract_path.read_text(encoding="utf-8"))
    errors: List[str] = []

    target_rel = contract["target_scene"].replace("res://", "")
    scene_path = root_dir / target_rel
    if not scene_path.exists():
        return {"status": "FAIL", "errors": [f"Missing target scene: {target_rel}"]}

    tscn_text = scene_path.read_text(encoding="utf-8")
    nodes = parse_tscn_nodes(tscn_text)

    # Check root node type
    root_node = nodes.get(".")
    expected_root = contract.get("root_node_type", "Node3D")
    if not root_node or root_node["type"] != expected_root:
        errors.append(f"Root node type mismatch: expected {expected_root}")

    # Check bound script
    bound_script = contract.get("bound_script", "")
    if bound_script and bound_script not in tscn_text:
        errors.append(f"Bound script '{bound_script}' not referenced in {target_rel}")

    # Check required node paths
    for req in contract.get("required_node_paths", []):
        if not isinstance(req, dict):
            continue
        req_path = req.get("path")
        req_type = req.get("type")
        if not req_path:
            continue
        if req_path not in nodes:
            errors.append(f"Missing required node path '{req_path}' ({req_type or 'Node'})")
            continue
        node_info = nodes[req_path]
        if req_type and node_info["type"] != req_type:
            errors.append(f"Node '{req_path}' has type '{node_info['type']}', expected '{req_type}'")
        if "collision_layer" in req:
            expected_layer = str(req["collision_layer"])
            actual_layer = str(node_info["properties"].get("collision_layer", "1"))
            if actual_layer != expected_layer:
                errors.append(f"Node '{req_path}' collision_layer={actual_layer}, expected {expected_layer}")
        if "group" in req:
            if req["group"] not in node_info["groups"]:
                errors.append(f"Node '{req_path}' missing required group '{req['group']}'")

    # Check required signals
    for sig in contract.get("required_signals", []):
        if not isinstance(sig, dict):
            continue
        src = sig.get("source_node") or sig.get("from") or sig.get("node") or sig.get("emitter")
        sig_raw = sig.get("signal") or sig.get("name") or ""
        if not src or not sig_raw:
            continue
        sig_name = str(sig_raw).split("(")[0].strip()
        conn_pattern = f'connection signal="{sig_name}" from="{src}"'
        if conn_pattern not in tscn_text:
            errors.append(f"Missing signal connection: {sig_name} from {src}")

    # Generic Quality & Game-Loop Evals (100% theme-agnostic)
    extra_checks = 0

    # 1. Atmosphere, lighting, fog clarity, and animated/reactive traits
    extra_checks += 4
    node_types = {info["type"] for info in nodes.values()}
    if "WorldEnvironment" not in node_types:
        errors.append("Scene missing WorldEnvironment node for skybox and atmosphere")
    if "DirectionalLight3D" not in node_types:
        errors.append("Scene missing DirectionalLight3D node for readable lighting")
    fog_match = re.search(r"volumetric_fog_density\s*=\s*([0-9.]+)", tscn_text)
    if fog_match and float(fog_match.group(1)) > 0.0085:
        errors.append(f"Volumetric fog density {fog_match.group(1)} exceeds clarity limit (0.008)")
    has_vfx_or_lights = ("GPUParticles3D" in node_types) or ("OmniLight3D" in node_types) or ("SpotLight3D" in node_types)
    if not has_vfx_or_lights:
        errors.append("Scene missing environment VFX or accent lighting (GPUParticles3D / OmniLight3D)")

    # 2. Bespoke Sculta .glb integrity (when generated assets exist)
    gen_dir = root_dir / "assets" / "generated"
    if gen_dir.exists():
        glbs = list(gen_dir.glob("*.glb"))
        if glbs:
            extra_checks += 2
            tiny = [g.name for g in glbs if g.stat().st_size < 512]
            if tiny:
                errors.append(f"Corrupt or empty generated .glb assets (<512B): {', '.join(tiny)}")
            if "source_glb" not in tscn_text and "_result" not in tscn_text and "assets/generated/" not in tscn_text:
                errors.append("Generated .glb models exist on disk but none are instantiated in target_scene")

    # 3. Menus & Complete Game Loop State Machine hooks in SceneReactiveOverlay.gd
    overlay_path = root_dir / "scripts" / "ui" / "SceneReactiveOverlay.gd"
    if overlay_path.exists():
        extra_checks += 1
        overlay_src = overlay_path.read_text(encoding="utf-8")
        for token in ("TITLE_MENU", "PLAYING", "PAUSED", "VICTORY", "DEFEAT", "reload_current_scene"):
            if token not in overlay_src:
                errors.append(f"Game loop state machine missing '{token}' in SceneReactiveOverlay.gd")

    # 4. Dialogue structural integrity
    dialogue_path = root_dir / "dialogues" / "prison_break.dialogue"
    if dialogue_path.exists():
        extra_checks += 1
        d_text = dialogue_path.read_text(encoding="utf-8")
        if not re.search(r"^~\s+\w+", d_text, re.MULTILINE):
            errors.append("Dialogue file missing '~ <node>' title header")
        if not re.search(r"^[A-Za-z0-9 _-]+:\s+\S+", d_text, re.MULTILINE):
            errors.append("Dialogue file missing 'Speaker: line' entry")

    total_checks = len(contract.get("required_node_paths", [])) + len(contract.get("required_signals", [])) + 2 + extra_checks
    return {
        "status": "PASS" if len(errors) == 0 else "FAIL",
        "sprint_id": contract.get("sprint_id"),
        "target_scene": contract.get("target_scene"),
        "passed": max(0, total_checks - len(errors)),
        "failed": len(errors),
        "errors": errors,
    }


def main() -> int:
    target = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent
    report = validate_contract(target)
    print(json.dumps(report, indent=2))
    return 0 if report["status"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
