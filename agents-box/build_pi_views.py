"""Build local view adapters against the exact installed Zeron template.

These generated files belong to the plugin only. Never write to a template.
"""
import argparse
import hashlib
from pathlib import Path

ROOT = Path(__file__).resolve().parent
TEMPLATES = Path.home()/".zeron/templates/.zeron"
MARK = "-- Begin native view with local Transcript and Activity.\n"
DS_HASHES = {
    "transcript": "5b0db23e37ddcf56dda41508facb7620de4522272c2d7345ed771d4af361d92e",
    "activity": "e4dc726fc3eb3babc20310016f8577ef2cccac5ca7a3801e436bc710b00fbe9b",
}
TARGETS = {
    "session": ("a7ac642a98172f4a98f97fdfab05c1208694aad187c0182404d3bc940056d0e5",
                "messages = store.messages,",
                "messages = piHistory.bind(store.messages, store.session, which),"),
    "lane_tab": ("29caff56122da6e6440ad98712787aaf43a1a70f96bcdeb2fc56daeda24dca4b",
                 "messages = messages,",
                 'messages = if tab.kind == "subagent" then messages else piHistory.bind(messages, view.session, function() return chat end),'),
}

def source_path(key):
    return TEMPLATES/"screens/chat"/(key+".luau")

def replace_once(data, original, replacement):
    if data.count(original)!=1:
        raise ValueError("Unsupported Zeron template anchor: "+original)
    return data.replace(original,replacement)

def local_ds(name):
    data = (TEMPLATES/"ds"/(name+".luau")).read_bytes()
    if hashlib.sha256(data).hexdigest()!=DS_HASHES[name]:
        raise ValueError("Unsupported Zeron template: ds/"+name)
    return (data.decode().replace('require("@self/', 'require("@ds/')
            .replace('export type ', 'type '))

def transcript_module():
    activity = local_ds("activity")
    activity = replace_once(activity, "\tlive: (() -> boolean)?,",
                            "\tlive: (() -> boolean)?,\n\tpi_streaming: (() -> boolean)?,")
    # Only the default in open(), after choice(). Keep live() for the spinner.
    activity = replace_once(activity, "\t\treturn live()\n",
                            "\t\treturn live() or (props.pi_streaming ~= nil and props.pi_streaming())\n")
    transcript = local_ds("transcript")
    transcript = replace_once(transcript, "\tstreaming: boolean?,",
                              "\tstreaming: boolean?,\n\tpi_streaming: boolean?,")
    # blocks_of also handles nested work. The other site is the legacy tools list.
    for key in ("`{m.id}:{b.id}`", "m.id"):
        anchor = "Activity {\n\t\t\t\tkey = "+key+",\n"
        transcript = replace_once(transcript, anchor, anchor+
                                  "\t\t\t\tpi_streaming = function(): boolean return now().pi_streaming == true end,\n")
    transcript = replace_once(transcript, 'require("@ds/activity")', '(function()\n'+activity+'\nend)()')
    return '(function()\n'+transcript+'\nend)()'

def adapter(key, data):
    digest, original, replacement = TARGETS[key]
    if hashlib.sha256(data.encode()).hexdigest()!=digest:
        raise ValueError("Unsupported Zeron template: "+key)
    data = replace_once(data, original, replacement)
    data = replace_once(data, 'require("@ds/transcript")', transcript_module())
    # Embed our isolated presenter to avoid relative imports from an overridden
    # @app module resolving against the app instead of the plugin.
    history = (ROOT/"pi_history.luau").read_text()
    return ('-- Generated locally by build_pi_views.py for Zeron 0.3.33.\n'
            'local version = (ui.shared("about", {}):peek() or {}).app_version\n'
            'if version and version ~= "" and version ~= "0.3.33" then\n'
            f'    return require("@app-original/screens/chat/{key}")\nend\n'
            'local piHistory = (function()\n'+history+'\nend)()\n'
            +MARK+data)

def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--check",action="store_true")
    args = cli.parse_args()
    generated = {ROOT/("pi_view_"+key+".luau"):adapter(key,source_path(key).read_bytes().decode())
                 for key in TARGETS}
    for target, text in generated.items():
        if target.is_symlink():
            raise ValueError("Refusing symlink "+target.name)
        if target.exists() and target.read_text()==text:
            continue
        if args.check:
            raise SystemExit("Rebuild "+target.name)
        target.write_text(text)

if __name__=="__main__":
    main()
