const vscode = require('vscode');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn } = require('child_process');

const VIEW_ID = 'pointsTrackerView';
const PANEL_TITLE = 'Points Tracker 积分看板';

let statusBarItem;
let provider;
let panel;
let output;
let watchTimer;

function log(message) {
    if (output) {
        output.appendLine('[' + new Date().toLocaleString('zh-CN') + '] ' + message);
    }
}

function getRoot() {
    const value = vscode.workspace.getConfiguration('pointsTracker').get('dataDir');
    if (value && String(value).trim()) {
        return String(value).trim();
    }
    // 安装扩展时写入的安装目录，跟随当前项目位置，避免换机器/换盘符后找不到采集脚本
    try {
        const marker = fs.readFileSync(path.join(__dirname, 'root.txt'), 'utf8').replace(/^\uFEFF/, '').trim();
        if (marker) {
            return marker;
        }
    } catch (err) { }
    return path.join(os.homedir(), 'TraePointsTracker');
}

function getDataPath() {
    return path.join(getRoot(), 'data.json');
}

function readData() {
    try {
        const raw = fs.readFileSync(getDataPath(), 'utf8').replace(/^\uFEFF/, '');
        return { raw: raw, data: JSON.parse(raw) };
    } catch (err) {
        return null;
    }
}

function fmt(value, digits) {
    const d = typeof digits === 'number' ? digits : 2;
    const n = Number(value || 0);
    return n.toLocaleString('zh-CN', { minimumFractionDigits: d, maximumFractionDigits: d });
}

function cstDateKey(date) {
    const t = new Date(date.getTime() + 8 * 3600 * 1000);
    return t.getUTCFullYear() + '-' +
        String(t.getUTCMonth() + 1).padStart(2, '0') + '-' +
        String(t.getUTCDate()).padStart(2, '0');
}

function emptyData(message) {
    return {
        meta: {
            version: 1,
            generated_at: '',
            first_use_date: '',
            credit_to_cny: 0.025,
            range_start: '',
            range_end: '',
            active_days: 0,
            total_credits: 0,
            total_cost: 0,
            total_sessions: 0,
            avg_daily_credits: 0,
            max_day: null,
            models: {},
            last_success: null,
            last_error: message,
            last_attempt: ''
        },
        days: {}
    };
}

function buildHtml() {
    const tplPath = path.join(__dirname, 'media', 'template.html');
    let template;
    try {
        template = fs.readFileSync(tplPath, 'utf8');
    } catch (err) {
        log('读取模板失败：' + err.message);
        return '<!DOCTYPE html><html><body style="font-family:sans-serif;padding:24px;color:#ccc;background:#0d1117">' +
            '找不到看板模板：' + tplPath + '</body></html>';
    }

    const snapshot = readData();
    const json = snapshot ? snapshot.raw : JSON.stringify(emptyData('尚未生成数据，请点击右上角刷新按钮'));
    // 避免 JSON 中的内容提前闭合 script 标签，并处理行分隔符
    const safe = json
        .replace(/</g, '\\u003c')
        .replace(/\u2028/g, '\\u2028')
        .replace(/\u2029/g, '\\u2029');

    let html = template.replace('/*__DATA__*/', function () { return safe; });
    const csp = '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; img-src data:; style-src \'unsafe-inline\'; font-src data:; script-src \'unsafe-inline\';">';
    html = html.replace('<meta charset="utf-8">', '<meta charset="utf-8">' + csp);
    return html;
}

function updateStatusBar() {
    if (!statusBarItem) {
        return;
    }
    const snapshot = readData();
    if (!snapshot) {
        statusBarItem.text = '$(graph) 积分 --';
        statusBarItem.tooltip = 'Points Tracker：尚未生成数据，点击查看';
        statusBarItem.command = 'pointsTracker.open';
        statusBarItem.show();
        return;
    }

    const meta = snapshot.data.meta || {};
    const days = snapshot.data.days || {};
    const today = days[cstDateKey(new Date())];
    const credits = today ? Number(today.credits || 0) : 0;
    const cost = today ? Number(today.cost || 0) : 0;

    statusBarItem.text = '$(graph) 今日 ' + fmt(credits, 1) + ' 积分';
    const tooltip = new vscode.MarkdownString();
    tooltip.appendMarkdown('**Points Tracker**\n\n');
    tooltip.appendMarkdown('今日：' + fmt(credits, 2) + ' 积分 / ¥' + fmt(cost, 2) + '\n\n');
    tooltip.appendMarkdown('累计：' + fmt(meta.total_credits, 2) + ' 积分 / ¥' + fmt(meta.total_cost, 2) + '\n\n');
    tooltip.appendMarkdown('会话：' + fmt(meta.total_sessions, 0) + ' · 更新于 ' + (meta.generated_at || '-'));
    statusBarItem.tooltip = tooltip;
    statusBarItem.command = 'pointsTracker.open';
    statusBarItem.show();
}

class DashboardViewProvider {
    resolveWebviewView(view) {
        this.view = view;
        view.webview.options = { enableScripts: true };
        view.webview.html = buildHtml();
        attachRefreshHandler(view.webview);
        view.onDidDispose(function () {
            if (this.view === view) {
                this.view = undefined;
            }
        }.bind(this));
        log('右侧栏视图已加载');
    }

    refresh() {
        if (this.view) {
            this.view.webview.html = buildHtml();
        }
    }
}

function refreshViews() {
    if (provider) {
        provider.refresh();
    }
    if (panel) {
        panel.webview.html = buildHtml();
    }
    updateStatusBar();
}

function openPanel() {
    if (panel) {
        panel.reveal();
        panel.webview.html = buildHtml();
        return;
    }
    panel = vscode.window.createWebviewPanel(
        'pointsTrackerPanel',
        PANEL_TITLE,
        vscode.ViewColumn.One,
        { enableScripts: true, retainContextWhenHidden: true }
    );
    panel.webview.html = buildHtml();
    attachRefreshHandler(panel.webview);
    panel.onDidDispose(function () { panel = undefined; });
    log('已打开积分看板标签页');
}

function runCollector() {
    return new Promise(function (resolve, reject) {
        const root = getRoot();
        const script = path.join(root, 'run.ps1');
        if (!fs.existsSync(script)) {
            reject(new Error('未找到采集脚本：' + script));
            return;
        }
        let outputText = '';
        const child = spawn('powershell.exe', ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script], {
            cwd: root,
            windowsHide: true
        });
        child.stdout.on('data', function (chunk) { outputText += chunk.toString(); });
        child.stderr.on('data', function (chunk) { outputText += chunk.toString(); });
        child.on('error', reject);
        child.on('close', function (code) {
            if (code === 0) {
                resolve();
            } else {
                const tail = outputText.trim().split(/\r?\n/).slice(-3).join(' ');
                reject(new Error(tail || ('采集脚本退出码 ' + code)));
            }
        });
    });
}

async function refreshData() {
    log('开始刷新数据');
    await vscode.window.withProgress({
        location: vscode.ProgressLocation.Notification,
        title: 'Points Tracker：正在刷新积分数据'
    }, function () {
        return runCollector();
    });
    refreshViews();
    log('数据刷新完成');
    vscode.window.setStatusBarMessage('Points Tracker：数据已刷新', 4000);
}

function attachRefreshHandler(webview) {
    webview.onDidReceiveMessage(function (msg) {
        if (!msg || msg.type !== 'refresh') {
            return;
        }
        refreshData().catch(function (err) {
            log('刷新失败：' + err.message);
            try {
                webview.postMessage({ type: 'refresh-error', message: err.message });
            } catch (e) { }
        });
    });
}

function startWatching(context) {
    const dataPath = getDataPath();
    fs.watchFile(dataPath, { interval: 3000 }, function (current, previous) {
        if (current.mtimeMs !== previous.mtimeMs || current.size !== previous.size) {
            if (watchTimer) {
                clearTimeout(watchTimer);
            }
            watchTimer = setTimeout(refreshViews, 500);
        }
    });
    context.subscriptions.push({
        dispose: function () {
            if (watchTimer) {
                clearTimeout(watchTimer);
            }
            fs.unwatchFile(dataPath);
        }
    });
}

function activate(context) {
    output = vscode.window.createOutputChannel('Points Tracker');
    context.subscriptions.push(output);
    log('扩展已激活');

    statusBarItem = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Right, 100);
    statusBarItem.command = 'pointsTracker.open';
    statusBarItem.show();
    context.subscriptions.push(statusBarItem);

    provider = new DashboardViewProvider();
    context.subscriptions.push(vscode.window.registerWebviewViewProvider(VIEW_ID, provider, {
        webviewOptions: { retainContextWhenHidden: true }
    }));

    context.subscriptions.push(vscode.commands.registerCommand('pointsTracker.open', openPanel));
    context.subscriptions.push(vscode.commands.registerCommand('pointsTracker.openSidebar', async function () {
        try {
            await vscode.commands.executeCommand('workbench.view.extension.pointsTrackerContainer');
        } catch (err) {
            log('打开右侧栏失败：' + err.message);
        }
        try {
            await vscode.commands.executeCommand('pointsTrackerView.focus');
        } catch (err) {
            log('聚焦视图失败：' + err.message);
        }
    }));
    context.subscriptions.push(vscode.commands.registerCommand('pointsTracker.refresh', async function () {
        try {
            await refreshData();
        } catch (err) {
            log('刷新失败：' + err.message);
            vscode.window.showErrorMessage('Points Tracker 刷新失败：' + err.message);
        }
    }));

    updateStatusBar();
    startWatching(context);
}

function deactivate() {
    if (watchTimer) {
        clearTimeout(watchTimer);
    }
}

module.exports = { activate: activate, deactivate: deactivate };
