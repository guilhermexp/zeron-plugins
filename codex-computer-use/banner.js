// Runs after cua-repl's own banner, which defines `cua`.
//
// Codex types one key press per character and silently skips every character the keyboard layout
// has no single key for: accented letters, and with a Brazilian layout also ~ and ^.
// Quotes and the backtick are dead keys in other layouts, so they are pasted too.
// Control characters stay key presses: a line break still presses Return.
{
    const pasted = /[^\x00-\x7f]|['"`~^]/;
    const getApp = cua.getApp;
    cua.getApp = async function (...args) {
        const app = await getApp.apply(this, args);
        const typeText = app.typeText;
        app.typeText = async (text, ...rest) => {
            if (rest.length || !pasted.test(text)) return typeText(text, ...rest);
            for (const part of text.split(/([\x00-\x1f\x7f]+)/)) {
                if (pasted.test(part)) await app.paste(part, { format: "text" });
                else if (part) await typeText(part);
            }
        };
        return app;
    };
}
