'use strict';
const path = require('path');
const vscode = require('vscode');
const { LanguageClient, TransportKind } = require('vscode-languageclient/node');

let client;

function activate(context) {
  const serverModule = context.asAbsolutePath(path.join('server', 'server.js'));
  const settings = vscode.workspace.getConfiguration('fpr');
  const traceDir = settings.get('traceFreeze') ? context.logUri.fsPath : '';
  const options = { env: { ...process.env, FPR_LSP_TRACE_DIR: traceDir } };
  const serverOptions = {
    run: { module: serverModule, transport: TransportKind.stdio, options },
    debug: { module: serverModule, transport: TransportKind.stdio, options },
  };
  const clientOptions = {
    initializationOptions: {
      home: settings.get('home'), modulePaths: settings.get('modulePaths'),
      unresolvedNames: settings.get('unresolvedNames'), unsafeCalls: settings.get('unsafeCalls'),
      check: settings.get('check'), compilerPath: settings.get('compilerPath'), checkArgs: settings.get('checkArgs'),
    },
    synchronize: { configurationSection: 'fpr' },
    documentSelector: [{ scheme: 'file', language: 'fpr' }, { scheme: 'file', language: 'sol' }, { scheme: 'file', language: 'srs' }],
  };
  client = new LanguageClient('fprLs', 'FP-RISC Language Server', serverOptions, clientOptions);
  const ready = client.start();
  const output = vscode.window.createOutputChannel('FP-RISC Optimization Remarks');
  context.subscriptions.push(output);
  const sourceWatcher = vscode.workspace.createFileSystemWatcher('**/*.{fpr,sol,srs,toml,fpr-entry,lock}');
  const changed = type => uri => ready.then(() => client.sendNotification('workspace/didChangeWatchedFiles',
    { changes: [{ uri: uri.toString(), type }] })).catch(() => {});
  context.subscriptions.push(sourceWatcher, sourceWatcher.onDidCreate(changed(1)),
    sourceWatcher.onDidChange(changed(2)), sourceWatcher.onDidDelete(changed(3)));
  client.onNotification('fpr/remarksInvalidated', ({ message }) => {
    output.clear(); output.appendLine(`Remarks invalidated: ${message}. Run the command again.`);
  });
  const toolchainOutput = vscode.window.createOutputChannel('FP-RISC Toolchain');
  context.subscriptions.push(toolchainOutput, vscode.commands.registerCommand('fpr.showToolchain', async () => {
    const document = vscode.window.activeTextEditor?.document;
    if (!document || !['fpr', 'sol'].includes(document.languageId) || document.uri.scheme !== 'file') {
      vscode.window.showInformationMessage('Open an FP-RISC or Sol file first.'); return;
    }
    await ready;
    const result = await client.sendRequest('fpr/toolchain', { uri: document.uri.toString() });
    toolchainOutput.clear();
    if (result.status !== 'ok') toolchainOutput.appendLine(result.message);
    else {
      if (result.selection) toolchainOutput.appendLine(`${result.selection.component} ${result.selection.version}: ${result.selection.source}`);
      if (result.override) toolchainOutput.appendLine('Explicit compiler/home settings override automatic SDK discovery.');
      toolchainOutput.appendLine(`Compiler: ${result.compiler}`);
      toolchainOutput.appendLine(`Module home: ${result.moduleHome || '(not found)'}`);
      toolchainOutput.appendLine(`Module paths: ${result.modulePaths.join(', ')}`);
      toolchainOutput.appendLine(`Check flags: ${result.checkArgs.join(' ')}`);
    }
    toolchainOutput.show(true);
  }));
  context.subscriptions.push(vscode.commands.registerCommand('fpr.showOptimizationRemarks', async () => {
    const editor = vscode.window.activeTextEditor;
    if (!editor || editor.document.languageId !== 'fpr' || editor.document.uri.scheme !== 'file') {
      vscode.window.showInformationMessage('Open a native FP-RISC file to show optimization remarks.'); return;
    }
    const document = editor.document;
    if (document.isDirty) { vscode.window.showInformationMessage('Save the file before requesting optimization remarks.'); return; }
    const version = document.version;
    await ready;
    await vscode.window.withProgress({ location: vscode.ProgressLocation.Notification,
      title: 'FP-RISC: computing optimization remarks', cancellable: true }, async (_, token) => {
      const cancellation = token.onCancellationRequested(() => client.sendNotification('fpr/cancelOptimizationRemarks', {}).catch(() => {}));
      try {
        const result = await client.sendRequest('fpr/optimizationRemarks', { uri: document.uri.toString() });
        if (token.isCancellationRequested || document.version !== version || result.status === 'cancelled') return;
        if (result.status !== 'ok') { vscode.window.showInformationMessage(result.message || 'Remarks are unavailable.'); return; }
        output.clear();
        const records = result.records.filter(r => r.file === document.uri.fsPath);
        output.appendLine(`Optimization remarks for ${document.uri.fsPath} (definition summaries; pass attempts, not final-code guarantees)`);
        for (const r of records) output.appendLine(`${r.file}:${r.start ? r.start.line + 1 : 1}: ${r.owner}: [${r.kind}/${r.outcome}] ${r.message}`);
        if (!records.length) output.appendLine('No located optimization remarks for this file.');
        output.show(true);
      } catch (e) { vscode.window.showErrorMessage(`FP-RISC remarks: ${e.message}`); }
      finally { cancellation.dispose(); }
    });
  }));
}

function deactivate() {
  return client ? client.stop() : undefined;
}

module.exports = { activate, deactivate };
