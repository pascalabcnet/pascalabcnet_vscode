import * as vscode from 'vscode';
import { LanguageClient, State } from 'vscode-languageclient/node';

interface PackageSuggestion { Id: string; Version: string; Description?: string; }
interface RestoreResult { Success: boolean; Message?: string; }
interface RestoreProgress { operationId: string; stage: string; packageId: string; installedCount: number; cancelled: boolean; }

export function registerNuGet(client: LanguageClient): vscode.Disposable {
    const output = vscode.window.createOutputChannel('PascalABC.NET NuGet');
    const status = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 20);
    status.text = vscode.l10n.t('$(cloud-download) NuGet: Restore');
    status.command = 'pascalabc.nugetRestore';
    status.tooltip = vscode.l10n.t('Restore packages for the current PascalABC.NET file');
    const required = new Set<string>();
    let restoring = false;
    let report: vscode.Progress<{ message?: string }> | undefined;
    const updateStatus = () => {
        const uri = vscode.window.activeTextEditor?.document.uri.toString();
        if (uri && required.has(uri)) { status.show(); } else { status.hide(); }
    };
    const activeDocument = () => {
        const document = vscode.window.activeTextEditor?.document;
        if (!document || document.languageId !== 'pascalabc' || document.uri.scheme !== 'file') {
            throw new Error(vscode.l10n.t('Open a saved PascalABC.NET source file to use NuGet.'));
        }
        if (!client.isRunning()) { throw new Error(vscode.l10n.t('PascalABC.NET Language Server is not running.')); }
        return document;
    };
    const command = (name: string, action: () => Promise<void>) => vscode.commands.registerCommand(name, async () => {
        try { await action(); } catch (error) {
            if (error instanceof vscode.CancellationError || (error as {code?: number})?.code === -32800) { return; }
            const message = error instanceof Error ? error.message : String(error);
            output.appendLine(message);
            void vscode.window.showErrorMessage(vscode.l10n.t('NuGet: {0}', message));
        }
    });
    async function discover<T>(method: string, params: object): Promise<T> {
        return vscode.window.withProgress({ location: vscode.ProgressLocation.Notification, title: 'NuGet', cancellable: true },
            (_, token) => client.sendRequest<T>(method, params, token));
    }
    async function selectVersion(document: vscode.TextDocument, packageId: string, fromSearch = false): Promise<void> {
        if (!/^[A-Za-z0-9_.-]+$/.test(packageId)) { throw new Error(vscode.l10n.t('Invalid NuGet package ID.')); }
        const versions = await discover<string[]>('pascalabc/nugetPackageVersions', {uri: document.uri.toString(), packageId, prefix: ''});
        if (!versions.length) { void vscode.window.showInformationMessage(vscode.l10n.t('NuGet: no package versions found.')); return; }
        const version = await vscode.window.showQuickPick(versions, {
            title: fromSearch
                ? vscode.l10n.t('NuGet — step 3 of 3: select a version of {0}', packageId)
                : vscode.l10n.t('NuGet — step 2 of 2: select a version of {0}', packageId),
            placeHolder: vscode.l10n.t('Now choose a version (for example, 13.0.3) and press Enter')
        });
        if (!version) { return; }
        if (!/^[A-Za-z0-9.+-]+$/.test(version)) { throw new Error(vscode.l10n.t('Invalid NuGet version.')); }
        const directive = `{$package ${packageId} ${version}}`;
        const existing = /^\s*\{\$package\s+([^\s}]+)[^}]*\}/gim;
        let match: RegExpExecArray | null;
        let range: vscode.Range | undefined;
        while ((match = existing.exec(document.getText()))) {
            if (match[1].toLowerCase() === packageId.toLowerCase()) {
                range = new vscode.Range(document.positionAt(match.index), document.positionAt(match.index + match[0].length));
                break;
            }
        }
        const edit = new vscode.WorkspaceEdit();
        if (range) { edit.replace(document.uri, range, directive); }
        else { edit.insert(document.uri, new vscode.Position(0, 0), directive + (document.eol === vscode.EndOfLine.CRLF ? '\r\n' : '\n')); }
        if (!await vscode.workspace.applyEdit(edit)) { throw new Error(vscode.l10n.t('Could not add the package directive.')); }
        await vscode.window.showTextDocument(document);
    }
    return vscode.Disposable.from(output, status,
        client.onDidChangeState(event => {
            if (event.newState === State.Stopped) { required.clear(); status.hide(); }
        }),
        vscode.window.onDidChangeActiveTextEditor(updateStatus),
        vscode.workspace.onDidCloseTextDocument(document => { required.delete(document.uri.toString()); updateStatus(); }),
        client.onNotification('pascalabc/nugetRestoreRequired', (value: {uri: string; required: boolean}) => {
            const uri = vscode.Uri.parse(value.uri).toString();
            if (value.required) { required.add(uri); } else { required.delete(uri); }
            updateStatus();
        }),
        client.onNotification('pascalabc/nugetRestoreProgress', (value: RestoreProgress) => {
            if (value.stage === 'heartbeat') { return; }
            const stage = value.stage === 'begin' ? vscode.l10n.t('Restore started')
                : value.stage === 'installed' ? vscode.l10n.t('Package installed')
                : value.stage === 'end' ? vscode.l10n.t('Restore finished')
                : value.stage;
            let message = vscode.l10n.t('{0}: {1} (installed: {2})', stage, value.packageId || '', value.installedCount);
            if (value.cancelled) { message += vscode.l10n.t(' — cancelled'); }
            output.appendLine(message);
            report?.report({message});
        }),
        command('pascalabc.nugetSearch', async () => {
            const document = activeDocument();
            const prefix = await vscode.window.showInputBox({
                title: vscode.l10n.t('NuGet — step 1 of 3: search for a package'),
                prompt: vscode.l10n.t('Enter the package name, for example Newtonsoft.Json. The version is chosen later.'),
                placeHolder: vscode.l10n.t('Package name, not a version number')
            });
            if (!prefix?.trim()) { return; }
            const packages = await discover<PackageSuggestion[]>('pascalabc/searchNuGetPackages', {uri: document.uri.toString(), prefix: prefix.trim()});
            if (!packages.length) { void vscode.window.showInformationMessage(vscode.l10n.t('NuGet: no packages found.')); return; }
            const selected = await vscode.window.showQuickPick(packages.map(item => ({label: item.Id, detail: item.Description, packageId: item.Id})), {
                title: vscode.l10n.t('NuGet — step 2 of 3: select the PACKAGE, then we will choose the version'),
                placeHolder: vscode.l10n.t('Use the arrow keys to select the package and press Enter. Do not enter a version number here.')
            });
            if (selected) { await selectVersion(document, selected.packageId, true); }
        }),
        command('pascalabc.nugetVersions', async () => {
            const document = activeDocument();
            const id = await vscode.window.showInputBox({
                title: vscode.l10n.t('NuGet — step 1 of 2: package name'),
                prompt: vscode.l10n.t('Enter the exact package name (for example, Newtonsoft.Json). Then we will choose a version.')
            });
            if (id?.trim()) { await selectVersion(document, id.trim()); }
        }),
        command('pascalabc.nugetRestore', async () => {
            const document = activeDocument();
            if (restoring) { void vscode.window.showInformationMessage(vscode.l10n.t('NuGet package restore is already running.')); return; }
            restoring = true;
            try {
                await vscode.window.withProgress({location: vscode.ProgressLocation.Notification, title: vscode.l10n.t('NuGet: restoring packages'), cancellable: true}, async (progress, token) => {
                    report = progress;
                    const cancel = token.onCancellationRequested(() => {
                        void client.sendRequest('pascalabc/cancelNuGetRestore').catch(error => output.appendLine(String(error)));
                    });
                    try {
                        const result = await client.sendRequest<RestoreResult>('pascalabc/restoreNuGetPackages', {uri: document.uri.toString()}, token);
                        if (token.isCancellationRequested) { return; }
                        if (!result.Success) { throw new Error(result.Message || vscode.l10n.t('Package restore did not complete.')); }
                        required.delete(document.uri.toString()); updateStatus();
                        void vscode.window.showInformationMessage(vscode.l10n.t('NuGet packages restored.'));
                    } finally { cancel.dispose(); report = undefined; }
                });
            } finally { restoring = false; }
        })
    );
}
