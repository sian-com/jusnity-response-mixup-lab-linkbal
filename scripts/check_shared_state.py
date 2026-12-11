#!/usr/bin/env python3
"""リクエストの間で共有される状態を作る記述を見つける、教材用の小さな自動検査（標準ライブラリだけ）。

検出する形（教材で選んだ形に絞った簡易検査。すべての共有状態を見つけるものではない）:
  R1  モジュールで1つだけ作った部品（同じファイルで定義したクラスのインスタンス）の
      __init__ 以外のメソッドが self.<名前> に代入している（CWE-488 の Singleton Member Field の形）
  R2  関数の中の global 文
  R3  モジュールで作った dict / list / set を、関数の中で書き換えている
      （添字への代入・del・append / update / setdefault / pop / clear / add / extend / insert / remove）

使い方:  python3 scripts/check_shared_state.py app/main.py [ほかのファイル ...]
終了コード:  0 = 見つからない、1 = 見つかった、2 = 引数・構文の誤り
"""
import ast
import sys

MUTATORS = {"append", "update", "setdefault", "pop", "popitem", "clear", "add", "extend", "insert", "remove", "discard"}


def module_level_names(tree: ast.Module):
    classes = {n.name: n for n in tree.body if isinstance(n, ast.ClassDef)}
    singletons, mutables = {}, set()
    for node in tree.body:
        targets, value = [], None
        if isinstance(node, ast.Assign):
            targets, value = node.targets, node.value
        elif isinstance(node, ast.AnnAssign) and node.value is not None:
            targets, value = [node.target], node.value
        for t in targets:
            if not isinstance(t, ast.Name):
                continue
            if isinstance(value, ast.Call) and isinstance(value.func, ast.Name):
                if value.func.id in classes:
                    singletons[t.id] = classes[value.func.id]
                elif value.func.id in {"dict", "list", "set", "defaultdict", "OrderedDict"}:
                    mutables.add(t.id)
            elif isinstance(value, (ast.Dict, ast.List, ast.Set, ast.DictComp, ast.ListComp, ast.SetComp)):
                mutables.add(t.id)
    return singletons, mutables


def check_file(path: str) -> list[str]:
    with open(path, encoding="utf-8") as f:
        tree = ast.parse(f.read(), filename=path)
    findings = []
    singletons, mutables = module_level_names(tree)

    for inst, cls in singletons.items():
        for fn in cls.body:
            if not isinstance(fn, (ast.FunctionDef, ast.AsyncFunctionDef)) or fn.name == "__init__":
                continue
            for node in ast.walk(fn):
                tgts = node.targets if isinstance(node, ast.Assign) else [node.target] if isinstance(node, (ast.AugAssign, ast.AnnAssign)) else []
                for t in tgts:
                    if isinstance(t, ast.Attribute) and isinstance(t.value, ast.Name) and t.value.id == "self":
                        findings.append(
                            f"{path}:{t.lineno}: R1 module-level instance '{inst}' of class '{cls.name}' stores state in self.{t.attr} inside {fn.name}()"
                        )

    for fn in ast.walk(tree):
        if not isinstance(fn, (ast.FunctionDef, ast.AsyncFunctionDef)):
            continue
        for node in ast.walk(fn):
            if isinstance(node, ast.Global):
                findings.append(f"{path}:{node.lineno}: R2 'global {', '.join(node.names)}' inside {fn.name}()")
            elif isinstance(node, (ast.Assign, ast.AugAssign, ast.Delete)):
                tgts = node.targets if isinstance(node, (ast.Assign, ast.Delete)) else [node.target]
                for t in tgts:
                    if isinstance(t, ast.Subscript) and isinstance(t.value, ast.Name) and t.value.id in mutables:
                        findings.append(f"{path}:{node.lineno}: R3 module-level container '{t.value.id}' is modified inside {fn.name}()")
            elif isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
                owner = node.func.value
                if isinstance(owner, ast.Name) and owner.id in mutables and node.func.attr in MUTATORS:
                    findings.append(f"{path}:{node.lineno}: R3 module-level container '{owner.id}' is modified by .{node.func.attr}() inside {fn.name}()")
    return sorted(set(findings), key=lambda f: (f.rsplit(":", 2)[0].rsplit(":", 1)[0], int(f.split(": ", 1)[0].rsplit(":", 1)[1])))


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print("usage: python3 scripts/check_shared_state.py app/main.py [more.py ...]", file=sys.stderr)
        return 2
    findings = []
    for path in argv[1:]:
        try:
            findings += check_file(path)
        except (OSError, SyntaxError) as e:
            print(f"ERROR: {path}: {e}", file=sys.stderr)
            return 2
    for f in findings:
        print(f)
    if findings:
        print(f"SHARED STATE FOUND: {len(findings)} finding(s)")
        return 1
    print("NO SHARED PER-REQUEST STATE FOUND")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
