"""Verify screen boundaries in the local Zeron install, plus the renderer contract."""
from pathlib import Path
import json
import shutil
import subprocess
import unittest
from unittest.mock import patch
import build_pi_views as build

ROOT = Path(__file__).parent
DS = build.TEMPLATES/"ds"
STREAM = "pi_streaming = function(): boolean return now().pi_streaming == true end,"
DEFAULT = "return live() or (props.pi_streaming ~= nil and props.pi_streaming())"

def native_ds(name):
    return ((DS/(name+".luau")).read_bytes().decode()
            .replace('require("@self/', 'require("@ds/')
            .replace('export type ', 'type '))

class PiViews(unittest.TestCase):
    def views(self):
        for key in build.TARGETS:
            source = build.source_path(key)
            if not source.is_file():
                self.skipTest('no Zeron template')
            data = source.read_bytes().decode()
            yield key, data, build.adapter(key,data)

    def unwrap(self, source, name, module):
        before, start, rest = source.partition(f"local {name} = (function()\n")
        self.assertTrue(start, "Missing local "+module)
        body, end, after = rest.rpartition("\nend)()")
        self.assertTrue(end)
        return before+f'local {name} = require("@ds/{module}")'+after, body

    def test_views_are_read_only(self):
        for key, data, rendered in self.views():
            _, before, after = build.TARGETS[key]
            guard = ('if version and version ~= "" and version ~= "0.3.33" then\n'
                     f'    return require("@app-original/screens/chat/{key}")\nend\n')
            self.assertIn(guard,rendered.split("local piHistory =",1)[0])
            self.assertIn(after,rendered)
            screen, transcript = self.unwrap(rendered.split(build.MARK,1)[1],"T","transcript")
            transcript, activity = self.unwrap(transcript,"Activity","activity")
            self.assertEqual(screen.replace(after,before).encode(),data.encode())
            # Allow only the extra optional fields, two callbacks and the open default.
            self.assertEqual(transcript.count("pi_streaming: boolean?,"),1)
            self.assertEqual(activity.count("pi_streaming: (() -> boolean)?,"),1)
            transcript = transcript.replace("\tpi_streaming: boolean?,\n","").replace("\t"*4+STREAM+"\n","")
            activity = activity.replace("\tpi_streaming: (() -> boolean)?,\n","").replace(DEFAULT,"return live()")
            self.assertEqual(transcript.encode(),native_ds("transcript").encode())
            self.assertEqual(activity.encode(),native_ds("activity").encode())
            self.assertEqual(rendered.count('T.Transcript {'),1)
            self.assertNotIn('native:push',rendered)

    def test_streaming_only_expands_reply_groups(self):
        for key, _, rendered in self.views():
            screen = rendered.split(build.MARK,1)[1].replace("\t","")
            self.assertEqual(screen.count(STREAM),2,key)
            self.assertIn('if b.kind == "tools" or b.kind == "work" then\n'
                          'return Activity {\nkey = `{m.id}:{b.id}`,\n'+STREAM,screen)
            self.assertIn('return brow:get().blocks or {}\nend, m, now, draft, view)',screen)
            self.assertIn('Activity {\nkey = m.id,\n'+STREAM,screen)
            self.assertIn('local function now(): Message\nreturn row:get()',screen)
            self.assertIn('local function open(): boolean\nlocal c = choice()\n'
                          'if c ~= nil then\nreturn c\nend\n'+DEFAULT+'\nend',screen)
            self.assertIn('choose(not open())',screen)
            self.assertIn('local working = live()',screen)
            self.assertIn('if working\nthen ui.show(\nlive,\nstatus.StatusIcon { kind = "working"',screen)
            self.assertIn('return live() and place() == count:get()',screen)
            self.assertIn('return brow:get().live == true',screen)
            self.assertIn('return now().streaming == true and text() == ""',screen)
            self.assertIn('role: "user" | "assistant" | "switch" | "wake"',screen)
            if key == "lane_tab":
                self.assertIn('if tab.kind == "subagent" then messages else piHistory.bind',screen)

    def test_unrecognized_template_fails_before_install(self):
        for key, (_,before,_) in build.TARGETS.items():
            with self.assertRaises(ValueError):
                build.adapter(key,'local T = require("@ds/transcript")\n'+before)

    def test_ds_drift_fails_before_install(self):
        read = Path.read_bytes
        for name in ("transcript","activity"):
            def altered(path):
                data = read(path)
                return data.replace(b"\n",b"\r\n") if path == DS/(name+".luau") else data
            for key, data, _ in self.views():
                with self.subTest(key=key,name=name), patch.object(Path,"read_bytes",altered):
                    with self.assertRaisesRegex(ValueError,name):
                        build.adapter(key,data)

    @unittest.skipUnless(shutil.which("lua"),"Lua required")
    def test_pi_stream(self):
        subprocess.run(["lua","test_pi_history.lua"],cwd=ROOT,check=True)

    def test_registered_screens(self):
        manifest = json.loads((ROOT/"zeron-plugin.json").read_bytes())
        init = (ROOT/"init.luau").read_text()
        for key in build.TARGETS:
            module = "@app/screens/chat/"+key
            self.assertIn(module,manifest["ui"]["replace"])
            self.assertIn('module = "'+module+'"',init)
        self.assertIn("r.pi_stream",init)
