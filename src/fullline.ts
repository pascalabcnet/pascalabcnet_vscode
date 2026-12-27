import * as vscode from 'vscode';
import { spawn } from 'child_process';
import * as crypto from 'crypto';
import * as fs from 'fs';
import * as http from 'http';
import * as os from 'os';
import * as path from 'path';
import * as readline from 'readline';

// Lifecycle of the AI full-line completion components. Everything installs
// OUTSIDE the extension folder (%LOCALAPPDATA%\PascalABC.NET\llama.cpp), so
// extension updates never wipe it. The LSP plugin is loaded through
// --plugins-dir <installDir>/LspPlugins/FullLineCompletion (a per-plugin
// subfolder so several plugins never share the LspPlugins root); the plugin
// itself spawns llama-server from fullline-setup.json and writes
// llama-server-state.json for hosts.

export interface FullLineSetupConfig {
    schemaVersion?: number;
    createdAt?: string;
    toolVersion?: string;
    os?: string;
    arch?: string;
    deviceClass?: string;
    deviceName?: string | null;
    llamaTag?: string;
    asset?: string;
    installDir?: string;
    serverPath?: string;
    modelPath?: string | null;
    modelUrl?: string | null;
    modelRevision?: string | null;
    modelSizeBytes?: number | null;
    modelSha256?: string | null;
}

export interface LlamaServerState {
    pid: number;
    port: number;
    startedAtUtc?: string;
    serverPath?: string | null;
}

export interface SetupProgress {
    event: 'stage' | 'progress' | 'done';
    stage?: string;
    message?: string;
    received?: number;
    total?: number | null;
    config?: string;
}

export interface FullLineSettings {
    enabled: boolean;
    device: string;
}

export const LSP_PLUGINS_DIR_NAME = 'LspPlugins';
export const PLUGIN_DIR_NAME = 'FullLineCompletion';
export const PLUGIN_DLL_NAME = 'FullLineCompletionLspPlugin.dll';
export const DIR_ENV_VARIABLE = 'PABC_FULLLINE_DIR';
export const URL_ENV_VARIABLE = 'PABC_LLM_URL';

const PLUGIN_DEPS_FILE_NAME = 'FullLineCompletionLspPlugin.deps.json';
const TREE_SITTER_ASSEMBLY_NAME = 'PascalABCNet.TreeSitter.dll';
const PLUGIN_RUNTIMES_DIR_NAME = 'runtimes';
const PLUGIN_BUNDLE_DIR_NAME = 'fullline';
const PLUGIN_BUNDLE_MANIFEST_NAME = '.bundle-manifest.json';
const PLUGIN_MANIFEST_SCHEMA_VERSION = 1;
const SETUP_DLL_NAME = 'FullLineCompletionSetup.dll';
const CONFIG_FILE_NAME = 'fullline-setup.json';
const STATE_FILE_NAME = 'llama-server-state.json';
const HEALTH_TIMEOUT_MS = 15 * 60 * 1000;

export function getFullLineSettings(): FullLineSettings {
    const configuration = vscode.workspace.getConfiguration('pascalabc');
    return {
        enabled: configuration.get<boolean>('fullLineCompletion.enabled', false),
        device: configuration.get<string>('fullLineCompletion.device', 'auto')
    };
}

// The recommended model is an implementation detail pinned to a Hugging Face
// revision and updated with each extension release — deliberately not a user
// setting. For development PABC_FULLLINE_MODEL_URL overrides the URL.
export const RECOMMENDED_MODEL_URL =
    'https://huggingface.co/PascalABCNET/Qwen-Coder-1.5B_Q4_K_M_full_line_completion' +
    '/resolve/0335a690e63d4c499b225b84690f6627d4b36b6b/completion_qwen_pascal_q4_k_m.gguf';
export const RECOMMENDED_MODEL_REVISION = '0335a690e63d4c499b225b84690f6627d4b36b6b';

export function resolveModelUrl(): string {
    return (process.env.PABC_FULLLINE_MODEL_URL ?? '').trim() || RECOMMENDED_MODEL_URL;
}

export function getInstallDir(): string {
    return path.join(getFullLineRootDir(), 'llama.cpp');
}

// The AppData root shared by all PascalABC.NET hosts: llama.cpp/ holds the
// server and the model, LspPlugins/ (a sibling) is the root for plugins, and
// LspPlugins/FullLineCompletion/ holds our managed LSP plugin and tree-sitter
// runtime. Keeping our files in a subfolder leaves the shared LspPlugins root
// clean for other plugins.
export function getFullLineRootDir(): string {
    const applicationDataDirectory = process.platform === 'win32'
        ? path.join(
            process.env.LOCALAPPDATA ?? path.join(os.homedir(), 'AppData', 'Local'),
            'PascalABC.NET')
        : path.join(os.homedir(), '.local', 'share', 'PascalABC.NET');
    return applicationDataDirectory;
}

export function getPluginsRootDir(installDir: string): string {
    // installDir is <root>/llama.cpp; the shared plugin root lives next to it.
    return path.join(path.dirname(installDir), LSP_PLUGINS_DIR_NAME);
}

export function getPluginsDir(installDir: string): string {
    // Per-plugin folder passed to the language server as --plugins-dir.
    return path.join(getPluginsRootDir(installDir), PLUGIN_DIR_NAME);
}

export function getConfigPath(installDir: string): string {
    return path.join(installDir, CONFIG_FILE_NAME);
}

export function getPluginDeployPath(installDir: string): string {
    return path.join(getPluginsDir(installDir), PLUGIN_DLL_NAME);
}

export function readSetupConfig(installDir: string): FullLineSetupConfig | undefined {
    try {
        return normalizeKeys(
            JSON.parse(fs.readFileSync(getConfigPath(installDir), 'utf8'))) as FullLineSetupConfig;
    } catch {
        return undefined;
    }
}

export function readServerState(installDir: string): LlamaServerState | undefined {
    try {
        return normalizeKeys(JSON.parse(
            fs.readFileSync(path.join(installDir, STATE_FILE_NAME), 'utf8'))) as unknown as LlamaServerState;
    } catch {
        return undefined;
    }
}

// The setup tool and the plugin write JSON with default System.Text.Json
// naming (PascalCase: "Port", "ModelPath", ...); TypeScript reads camelCase.
// Normalizing keys once at read keeps the mismatch out of every call site.
function normalizeKeys(value: unknown): Record<string, unknown> {
    const normalized: Record<string, unknown> = {};
    for (const [key, item] of Object.entries(value as Record<string, unknown>)) {
        normalized[key.charAt(0).toLowerCase() + key.slice(1)] = item;
    }
    return normalized;
}

export function isInstalled(installDir: string): boolean {
    return fs.existsSync(getConfigPath(installDir)) &&
        fs.existsSync(getPluginDeployPath(installDir));
}

// RID of the running VS Code host; the VSIX bundle carries native libraries
// for every supported platform, but only the matching one is installed.
export function getHostRuntimeIdentifier(): string {
    const arch = process.arch === 'arm64' ? 'arm64' : 'x64';
    switch (process.platform) {
        case 'win32':
            return `win-${arch}`;
        case 'darwin':
            return `osx-${arch}`;
        case 'linux':
            return `linux-${arch}`;
        default:
            return `${process.platform}-${process.arch}`;
    }
}

// The plugin dll ships inside the VSIX (bundle approach) and is copied into
// the persistent install directory; re-copying keeps it in sync with extension
// updates. TreeSitter is not part of the language server host, so the managed
// assembly, deps.json and native parser libraries must be deployed next to the
// plugin as well. Only the current host RID is copied from the bundle.
interface PluginDeployFile {
    relativePath: string;
    sourcePath: string;
    targetPath: string;
    size: number;
}

interface PluginManifestFile {
    path: string;
    size: number;
}

interface PluginBundleManifest {
    schemaVersion: number;
    extensionVersion: string;
    bundleHash: string;
    files: PluginManifestFile[];
}

function getPluginDeployPlan(
    context: vscode.ExtensionContext,
    installDir: string
): PluginDeployFile[] {
    const bundleDir = context.asAbsolutePath(PLUGIN_BUNDLE_DIR_NAME);
    const requiredBundleFiles = [
        PLUGIN_DLL_NAME,
        PLUGIN_DEPS_FILE_NAME,
        TREE_SITTER_ASSEMBLY_NAME
    ];
    for (const fileName of requiredBundleFiles) {
        const sourcePath = path.join(bundleDir, fileName);
        if (!fs.existsSync(sourcePath)) {
            throw new Error(`Bundled plugin file was not found: ${sourcePath}`);
        }
    }

    const rid = getHostRuntimeIdentifier();
    const runtimeDir = path.join(bundleDir, PLUGIN_RUNTIMES_DIR_NAME, rid, 'native');
    if (!fs.existsSync(runtimeDir)) {
        throw new Error(
            `Bundled tree-sitter runtime was not found for ${rid}: ${runtimeDir}`);
    }

    const pluginsDir = getPluginsDir(installDir);
    const plan: PluginDeployFile[] = [];
    const addFile = (relativePath: string, sourcePath: string): void => {
        plan.push({
            relativePath: relativePath.split(path.sep).join('/'),
            sourcePath,
            targetPath: path.join(pluginsDir, relativePath),
            size: fs.statSync(sourcePath).size
        });
    };
    for (const fileName of requiredBundleFiles) {
        addFile(fileName, path.join(bundleDir, fileName));
    }
    const runtimeFiles = listFilesRecursive(runtimeDir);
    if (runtimeFiles.length === 0) {
        throw new Error(`Bundled tree-sitter runtime directory is empty: ${runtimeDir}`);
    }
    for (const relativePath of runtimeFiles) {
        addFile(
            path.join(PLUGIN_RUNTIMES_DIR_NAME, rid, 'native', relativePath),
            path.join(runtimeDir, relativePath));
    }
    return plan;
}

function listFilesRecursive(directory: string): string[] {
    const files: string[] = [];
    for (const entry of fs.readdirSync(directory, { withFileTypes: true })) {
        if (entry.isDirectory()) {
            for (const child of listFilesRecursive(path.join(directory, entry.name))) {
                files.push(path.join(entry.name, child));
            }
        } else if (entry.isFile()) {
            files.push(entry.name);
        }
    }
    return files.sort();
}

function getExtensionVersion(context: vscode.ExtensionContext): string {
    return context.extension?.packageJSON?.version ?? 'development';
}

// Fingerprint of the bundled plugin files
function computeBundleHash(
    plan: PluginDeployFile[],
    extensionVersion: string
): string {
    const hash = crypto.createHash('sha256');
    hash.update(`v${PLUGIN_MANIFEST_SCHEMA_VERSION}\0${extensionVersion}\0`);
    for (const file of [...plan].sort((a, b) =>
        a.relativePath.localeCompare(b.relativePath))) {
        const stat = fs.statSync(file.sourcePath);
        hash.update(`${file.relativePath}\0${stat.size}\0${stat.mtimeMs}\0`);
    }
    return hash.digest('hex');
}

function readPluginManifest(manifestPath: string): PluginBundleManifest | undefined {
    try {
        const parsed = JSON.parse(fs.readFileSync(manifestPath, 'utf8')) as unknown;
        if (!parsed || typeof parsed !== 'object') {
            return undefined;
        }
        const manifest = parsed as Partial<PluginBundleManifest>;
        if (manifest.schemaVersion !== PLUGIN_MANIFEST_SCHEMA_VERSION ||
            typeof manifest.extensionVersion !== 'string' ||
            typeof manifest.bundleHash !== 'string' ||
            !Array.isArray(manifest.files)) {
            return undefined;
        }
        const files: PluginManifestFile[] = [];
        for (const entry of manifest.files) {
            if (!entry || typeof entry.path !== 'string' ||
                typeof entry.size !== 'number') {
                return undefined;
            }
            files.push({ path: entry.path, size: entry.size });
        }
        return {
            schemaVersion: manifest.schemaVersion,
            extensionVersion: manifest.extensionVersion,
            bundleHash: manifest.bundleHash,
            files
        };
    } catch {
        return undefined;
    }
}

function writePluginManifest(
    manifestPath: string,
    manifest: PluginBundleManifest
): void {
    // Write the marker last (via a temp file + rename): an interrupted deploy
    // leaves the previous marker, so the next start sees the mismatch and
    // retries automatically.
    const temporaryPath = `${manifestPath}.tmp`;
    fs.writeFileSync(temporaryPath, `${JSON.stringify(manifest, null, 2)}\n`, 'utf8');
    fs.renameSync(temporaryPath, manifestPath);
}

// Startup check: decide from the manifest and cheap target file stats whether
// the deployed plugin is current. The manifest lives inside LspPlugins itself,
// so removing that folder also removes the marker; checking every listed file
// catches a partially deleted/corrupted deployment even if the marker survived.
export function isPluginDeployNeeded(
    context: vscode.ExtensionContext,
    installDir: string
): boolean {
    let plan: PluginDeployFile[];
    try {
        plan = getPluginDeployPlan(context, installDir);
    } catch {
        // Let deployPluginDll report the concrete missing-bundle error.
        return true;
    }
    const pluginsDir = getPluginsDir(installDir);
    const manifest = readPluginManifest(
        path.join(pluginsDir, PLUGIN_BUNDLE_MANIFEST_NAME));
    if (!manifest) {
        return true;
    }
    const extensionVersion = getExtensionVersion(context);
    if (manifest.extensionVersion !== extensionVersion ||
        manifest.bundleHash !== computeBundleHash(plan, extensionVersion) ||
        manifest.files.length !== plan.length) {
        return true;
    }
    for (const file of plan) {
        const manifestFile = manifest.files.find(entry => entry.path === file.relativePath);
        if (!manifestFile || manifestFile.size !== file.size) {
            return true;
        }
        try {
            const targetStat = fs.statSync(file.targetPath);
            if (!targetStat.isFile() || targetStat.size !== file.size) {
                return true;
            }
        } catch {
            return true;
        }
    }
    return false;
}

export async function deployPluginDll(
    context: vscode.ExtensionContext,
    installDir: string
): Promise<void> {
    const plan = getPluginDeployPlan(context, installDir);
    const pluginsDir = getPluginsDir(installDir);
    fs.mkdirSync(pluginsDir, { recursive: true });
    for (const file of plan) {
        fs.mkdirSync(path.dirname(file.targetPath), { recursive: true });
        await copyWithRetries(file.sourcePath, file.targetPath);
    }
    const extensionVersion = getExtensionVersion(context);
    writePluginManifest(
        path.join(pluginsDir, PLUGIN_BUNDLE_MANIFEST_NAME),
        {
            schemaVersion: PLUGIN_MANIFEST_SCHEMA_VERSION,
            extensionVersion,
            bundleHash: computeBundleHash(plan, extensionVersion),
            files: plan.map(file => ({
                path: file.relativePath,
                size: file.size
            }))
        });
}

async function copyWithRetries(sourcePath: string, targetPath: string): Promise<void> {
    let lastError: unknown;
    for (let attempt = 0; attempt < 20; attempt++) {
        try {
            fs.copyFileSync(sourcePath, targetPath);
            return;
        } catch (error) {
            lastError = error;
            await delay(250);
        }
    }
    throw lastError;
}

export async function stopLlamaServer(installDir: string): Promise<void> {
    const pid = readServerState(installDir)?.pid;
    try {
        fs.rmSync(path.join(installDir, STATE_FILE_NAME), { force: true });
    } catch {
        // Nothing to clean up.
    }
    if (!pid) {
        return;
    }
    try {
        process.kill(pid);
    } catch {
        // The process is already gone.
    }
    // The exe stays locked for a moment after kill(); deleting or replacing it
    // right away fails with EPERM on Windows.
    for (let attempt = 0; attempt < 20; attempt++) {
        try {
            process.kill(pid, 0);
            await delay(250);
        } catch {
            return;
        }
    }
}

export async function removeComponents(installDir: string): Promise<void> {
    await stopLlamaServer(installDir);
    fs.rmSync(installDir, {
        recursive: true,
        force: true,
        maxRetries: 10,
        retryDelay: 300
    });
    // Remove only our subfolder of the shared LspPlugins root; other plugins
    // must survive.
    fs.rmSync(getPluginsDir(installDir), {
        recursive: true,
        force: true,
        maxRetries: 10,
        retryDelay: 300
    });
    try {
        fs.rmdirSync(getPluginsRootDir(installDir));
    } catch {
        // The shared root may still contain other plugins.
    }
}

export interface SetupRunOptions {
    device: string;
    modelUrl?: string;
    modelRevision?: string;
}

// Runs FullLineCompletionSetup from the VSIX bundle with machine-readable
// progress (--progress json) and surfaces NDJSON events through onProgress.
export async function runSetup(
    context: vscode.ExtensionContext,
    dotnet: string,
    installDir: string,
    options: SetupRunOptions,
    onProgress: (progress: SetupProgress) => void,
    output: vscode.OutputChannel,
    token?: vscode.CancellationToken
): Promise<void> {
    const setupDll = context.asAbsolutePath(path.join('fullline', SETUP_DLL_NAME));
    if (!fs.existsSync(setupDll)) {
        throw new Error(`Bundled setup tool was not found: ${setupDll}`);
    }
    const args = [setupDll, '--dir', installDir, '--device', options.device, '--progress', 'json'];
    if (options.modelUrl) {
        args.push('--model-url', options.modelUrl);
        if (options.modelRevision) {
            args.push('--model-revision', options.modelRevision);
        }
    } else {
        args.push('--no-model');
    }
    output.appendLine(`Running setup: ${dotnet} ${args.join(' ')}`);

    await new Promise<void>((resolve, reject) => {
        const child = spawn(dotnet, args, { windowsHide: true });
        let settled = false;
        let cancelled = token?.isCancellationRequested ?? false;
        const cancelSubscription = token?.onCancellationRequested(() => {
            cancelled = true;
            child.kill();
        });
        const settle = (error?: Error): void => {
            if (settled) {
                return;
            }
            settled = true;
            cancelSubscription?.dispose();
            if (error) {
                reject(error);
            } else {
                resolve();
            }
        };
        child.on('error', error => settle(error));
        child.on('exit', code => {
            if (cancelled) {
                settle(new Error(vscode.l10n.t('Installation cancelled.')));
            } else if (code !== 0) {
                settle(new Error(`Setup exited with code ${String(code)}.`));
            } else {
                settle();
            }
        });
        if (child.stderr) {
            readline.createInterface({ input: child.stderr, crlfDelay: Infinity })
                .on('line', line => output.appendLine(line));
        }
        if (child.stdout) {
            readline.createInterface({ input: child.stdout, crlfDelay: Infinity })
                .on('line', line => {
                    if (line.startsWith('{')) {
                        try {
                            onProgress(JSON.parse(line) as SetupProgress);
                            return;
                        } catch {
                            // Not an NDJSON event after all.
                        }
                    }
                    output.appendLine(line);
                });
        }
    });
}

// Waits until the plugin-managed llama-server reports a loaded model
// (GET /health == 200). Returns false when readiness cannot be observed.
export async function waitForModelReady(
    installDir: string,
    onMessage?: (message: string) => void
): Promise<boolean> {
    // The state file is re-read on every poll: it can still hold the previous
    // session's llama-server when waiting starts, and the plugin rewrites it
    // only after spawning a new one. Latching onto the stale port once would
    // poll a dead server until the timeout.
    const deadline = Date.now() + HEALTH_TIMEOUT_MS;
    while (Date.now() < deadline) {
        const state = readServerState(installDir);
        if (state?.port) {
            if (await isHealthReady(state.port)) {
                return true;
            }
            onMessage?.(vscode.l10n.t('AI model is loading (llama-server, port {0})…', state.port));
        } else {
            onMessage?.(vscode.l10n.t('AI model is loading (llama-server is starting)…'));
        }
        await delay(1000);
    }
    return false;
}

function isHealthReady(port: number): Promise<boolean> {
    return new Promise<boolean>(resolve => {
        const request = http.get(
            { host: '127.0.0.1', port, path: '/health', timeout: 2000 },
            response => {
                response.resume();
                resolve(response.statusCode === 200);
            });
        request.on('timeout', () => {
            request.destroy();
            resolve(false);
        });
        request.on('error', () => resolve(false));
    });
}

function delay(milliseconds: number): Promise<void> {
    return new Promise<void>(resolve => setTimeout(resolve, milliseconds));
}
