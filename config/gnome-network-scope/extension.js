// Quick settings tile restricting this host to the LAN + Nebula, or to Nebula only
// (modules/nixos/network-scope.nix). Each restriction is a systemd unit loading an
// nftables table; the tile starts/stops them (allowed by polkit, no password) and reads
// their state when the quick settings open, so a change made with systemctl shows up too.
// @systemctl@ is substituted by modules/nixos/network-scope.nix.

import GObject from 'gi://GObject';
import Gio from 'gi://Gio';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import {QuickMenuToggle, SystemIndicator} from 'resource:///org/gnome/shell/ui/quickSettings.js';

const SYSTEMCTL = '@systemctl@';

// unit: null for no restriction
const SCOPES = [
    {id: 'internet', label: 'Internet', icon: 'web-browser-symbolic', unit: null},
    {id: 'lan', label: 'LAN + Nebula', icon: 'network-workgroup-symbolic', unit: 'network-scope-lan.service'},
    {id: 'nebula', label: 'Nebula only', icon: 'network-vpn-symbolic', unit: 'network-scope-nebula.service'},
];
const UNITS = SCOPES.filter(s => s.unit).map(s => s.unit);

const ScopeToggle = GObject.registerClass({
    Signals: {'scope-changed': {}},
}, class ScopeToggle extends QuickMenuToggle {
    constructor() {
        super({title: 'Network', iconName: SCOPES[0].icon, toggleMode: false});

        this._scope = null;
        this._last = 'lan';
        this._seq = 0;
        this._cancellable = new Gio.Cancellable();

        this._items = new Map();
        for (const scope of SCOPES) {
            const item = this.menu.addAction(scope.label, () => this.setScope(scope.id), scope.icon);
            this._items.set(scope.id, item);
        }

        // Main button: back to Internet, or to the last restriction
        this.connect('clicked', () => {
            if (this._scope === null)
                this.refresh();
            else
                this.setScope(this._scope === 'internet' ? this._last : 'internet');
        });

        this._show(null, 'Loading…');
    }

    refresh() {
        this._run(['is-active', ...UNITS], ++this._seq);
    }

    setScope(id) {
        const scope = SCOPES.find(s => s.id === id);
        // The conflicting unit is stopped by systemd itself. One unit per call: with
        // several, systemctl sends a single batch request, which polkit authorizes without
        // the unit name, so the rule of network-scope.nix wouldn't match it.
        const commands = scope.unit ? [['start', scope.unit]] : UNITS.map(unit => ['stop', unit]);
        const seq = ++this._seq;
        this._show(this._scope, 'Applying…');
        const next = () => {
            const command = commands.shift();
            if (command)
                this._run(['--no-ask-password', ...command], seq, next);
            else
                this._run(['is-active', ...UNITS], seq);
        };
        next();
    }

    // Only the latest call updates the tile, so a stale status never overwrites a change
    _run(args, seq, then = null) {
        try {
            const proc = Gio.Subprocess.new([SYSTEMCTL, ...args],
                Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_PIPE);
            proc.communicate_utf8_async(null, this._cancellable, (p, res) => {
                let stdout = '';
                try {
                    let stderr;
                    [, stdout, stderr] = p.communicate_utf8_finish(res);
                    if (!p.get_successful() && args[0] !== 'is-active')
                        console.warn(`network-scope ${args.join(' ')}: ${stderr.trim()}`);
                } catch (e) {
                    if (e.matches?.(Gio.IOErrorEnum, Gio.IOErrorEnum.CANCELLED))
                        return;
                    console.warn(`network-scope ${args.join(' ')}: ${e.message}`);
                }
                if (seq !== this._seq)
                    return;
                if (then) {
                    then();
                    return;
                }
                // is-active: one line per unit, in the order of UNITS (non-zero exit when
                // one is inactive, which is the normal case)
                const states = stdout.trim().split('\n');
                const active = SCOPES.find(s => s.unit && states[UNITS.indexOf(s.unit)] === 'active');
                this._show(states.length === UNITS.length ? (active?.id ?? 'internet') : null);
            });
        } catch (e) {
            console.warn(`network-scope ${args.join(' ')}: ${e.message}`);
            this._show(null);
        }
    }

    _show(id, pending = null) {
        this._scope = id;
        const scope = SCOPES.find(s => s.id === id);
        if (scope && id !== 'internet')
            this._last = id;

        const subtitle = pending ?? scope?.label ?? 'Unknown';
        this.subtitle = subtitle;
        this.iconName = scope?.icon ?? SCOPES[0].icon;
        this.checked = id !== null && id !== 'internet';
        this.menu.setHeader(this.iconName, 'Network', subtitle);
        for (const [itemId, item] of this._items)
            item.setOrnament(itemId === id ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);

        this.emit('scope-changed');
    }

    get scope() {
        return this._scope;
    }

    destroy() {
        this._cancellable.cancel();
        super.destroy();
    }
});

const ScopeIndicator = GObject.registerClass(
class ScopeIndicator extends SystemIndicator {
    constructor() {
        super();

        // Top bar icon only while restricted
        this._icon = this._addIndicator();
        this._icon.visible = false;

        this._toggle = new ScopeToggle();
        this._toggle.connect('scope-changed', () => {
            const scope = this._toggle.scope;
            this._icon.iconName = this._toggle.iconName;
            this._icon.visible = scope !== null && scope !== 'internet';
        });
        this.quickSettingsItems.push(this._toggle);

        const quickSettings = Main.panel.statusArea.quickSettings;
        this._menuOpenId = quickSettings.menu.connect('open-state-changed', (_menu, open) => {
            if (open)
                this._toggle.refresh();
        });
        this._toggle.refresh();
    }

    destroy() {
        Main.panel.statusArea.quickSettings.menu.disconnect(this._menuOpenId);
        this.quickSettingsItems.forEach(item => item.destroy());
        super.destroy();
    }
});

export default class NetworkScopeExtension extends Extension {
    enable() {
        this._indicator = new ScopeIndicator();
        Main.panel.statusArea.quickSettings.addExternalIndicator(this._indicator);
    }

    disable() {
        this._indicator.destroy();
        this._indicator = null;
    }
}
