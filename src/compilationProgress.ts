import * as vscode from 'vscode';
import * as path from 'path';

export interface CompilerProgressEvent {
    id: number;
    event: 'compilerState' | 'compilerMessage';
    state?: string;
    fileName?: string;
    message?: string;
    linesCompiled?: number;
    errorCount?: number;
    warningCount?: number;
    nuGetStage?: string;
    nuGetInstalledCount?: number;
}

export class CompilationProgress implements vscode.Disposable {
    private readonly status = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left, 99);
    private readonly timer: ReturnType<typeof setTimeout>;

    constructor(private readonly output: vscode.OutputChannel) {
        this.status.name = 'PascalABC.NET Compilation';
        this.status.text = vscode.l10n.t('$(sync~spin) PascalABC.NET: compiling…');
        this.timer = setTimeout(() => this.status.show(), 600);
    }

    update(event: CompilerProgressEvent): void {
        if (event.event === 'compilerMessage') {
            if (event.message) { this.output.appendLine(event.message); }
            return;
        }
        // BeginCompileFile is raised when constructing a syntax tree from
        // source; ReadPCUFile is raised when the PCU reader starts reading it.
        // A failed PCU read can legitimately be followed by source compilation.
        if (event.fileName && event.state === 'BeginCompileFile') {
            this.output.appendLine(`Compiling source: ${event.fileName}`);
        } else if (event.fileName && event.state === 'ReadPCUFile') {
            this.output.appendLine(`Reading PCU: ${event.fileName}`);
        }
        const nuget = event.state === 'NuGetRestoreProgress';
        const file = event.fileName ? path.basename(event.fileName) : '';
        if (nuget) {
            this.status.text = file
                ? `$(sync~spin) PascalABC.NET: NuGet: ${file}`
                : '$(sync~spin) PascalABC.NET: NuGet…';
        } else {
            this.status.text = file
                ? vscode.l10n.t('$(sync~spin) PascalABC.NET: compiling: {0}', file)
                : vscode.l10n.t('$(sync~spin) PascalABC.NET: compiling…');
        }
        this.status.tooltip = nuget
            ? vscode.l10n.t('NuGet: {0}; installed: {1}', event.fileName || '', event.nuGetInstalledCount ?? 0)
            : vscode.l10n.t('Lines: {0}; errors: {1}; warnings: {2}', event.linesCompiled ?? 0, event.errorCount ?? 0, event.warningCount ?? 0);
    }

    dispose(): void {
        clearTimeout(this.timer);
        this.status.dispose();
    }
}
