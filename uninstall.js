// Removes the AI full-line completion runtime (llama.cpp and the completion
// model) and our plugin folder when the extension is fully uninstalled.
// Registered as the vscode:uninstall hook in package.json: VS Code runs it
// as a plain Node script on the first startup after the uninstall (no vscode
// API is available here). It does NOT run on updates — that is intentional.
'use strict';

const fs = require('fs');
const os = require('os');
const path = require('path');

const candidates = [];
if (process.platform === 'win32' && process.env.LOCALAPPDATA) {
    candidates.push(path.join(process.env.LOCALAPPDATA, 'PascalABC.NET', 'llama.cpp'));
}
// Same shape as Environment.SpecialFolder.LocalApplicationData in the setup
// tool; extra candidates cover .NET host differences across platforms.
candidates.push(path.join(os.homedir(), '.local', 'share', 'PascalABC.NET', 'llama.cpp'));
candidates.push(path.join(os.homedir(), 'Library', 'Application Support', 'PascalABC.NET', 'llama.cpp'));

function removeIfExists(target) {
    try {
        fs.rmSync(target, { recursive: true, force: true });
        return true;
    } catch (error) {
        console.error(`Failed to remove ${target}: ${error.message}`);
        return false;
    }
}

for (const llamaDir of candidates) {
    // Delete only our own installation: fullline-setup.json is the marker
    // written by FullLineCompletionSetup; the plugin lives in its own
    // LspPlugins/FullLineCompletion subfolder in the shared plugins root.
    const appDataRoot = path.dirname(llamaDir);
    const pluginsRoot = path.join(appDataRoot, 'LspPlugins');
    const pluginDir = path.join(pluginsRoot, 'FullLineCompletion');
    const hasRuntime = fs.existsSync(path.join(llamaDir, 'fullline-setup.json'));
    const hasPlugin = fs.existsSync(path.join(pluginDir, 'FullLineCompletionLspPlugin.dll'));

    if (!hasRuntime && !hasPlugin) {
        continue;
    }

    if (hasRuntime) {
        removeIfExists(llamaDir);
        console.log(`Removed full line completion runtime: ${llamaDir}`);
    }
    if (hasPlugin) {
        removeIfExists(pluginDir);
        console.log(`Removed full line completion plugin: ${pluginDir}`);
    }
    // Remove the shared root only when it is now empty.
    try {
        fs.rmdirSync(pluginsRoot);
    } catch {
        // Other plugins are still installed there.
    }
}
