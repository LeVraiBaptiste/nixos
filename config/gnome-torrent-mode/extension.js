// Quick settings tile switching the server's qBittorrent profile through
// `ssh torrent-mode@server <profile>` (modules/nixos/torrent-mode-server.nix).
// The state lives on the server only: it is read again every POLL_SECONDS, and every
// LIVE_SECONDS while the quick settings are open, so every workstation shows the current
// profile and speeds. Each call is a one-shot SSH connection, nothing stays open.
// @ssh@, @target@, @slow@ and @limited@ are substituted by modules/nixos/torrent-mode-gnome.nix.

import GObject from 'gi://GObject';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import {QuickMenuToggle, SystemIndicator} from 'resource:///org/gnome/shell/ui/quickSettings.js';

const SSH = '@ssh@';
const TARGET = '@target@';
const POLL_SECONDS = 30;
const LIVE_SECONDS = 2;
const DEFAULT_ICON = 'folder-download-symbolic';

const mib = bytes => `${bytes / 1048576} MB/s`;

const PROFILES = [
    {id: 'pause', label: 'Paused', name: 'Paused', icon: 'media-playback-pause-symbolic'},
    {id: 'slow', label: `Very limited (${mib(@slow@)})`, name: 'Very limited', icon: 'power-profile-power-saver-symbolic'},
    {id: 'limited', label: `Limited (${mib(@limited@)})`, name: 'Limited', icon: 'power-profile-balanced-symbolic'},
    {id: 'full', label: 'Unlimited', name: 'Unlimited', icon: DEFAULT_ICON},
];

// [value, unit] of a speed in bytes/s
function rate(bytes) {
    if (bytes >= 1048576)
        return [(bytes / 1048576).toFixed(1), 'MB/s'];
    return [String(Math.round(bytes / 1024)), 'KB/s'];
}

// "↓ 12.4  ↑ 1.1 MB/s", the unit written once when both share it
function speeds(down, up) {
    const [d, du] = rate(down);
    const [u, uu] = rate(up);
    return du === uu ? `↓ ${d}  ↑ ${u} ${uu}` : `↓ ${d} ${du}  ↑ ${u} ${uu}`;
}

const TorrentToggle = GObject.registerClass({
    Signals: {'mode-changed': {}},
}, class TorrentToggle extends QuickMenuToggle {
    constructor() {
        super({title: 'Torrents', iconName: DEFAULT_ICON, toggleMode: false});

        this._state = null;
        this._mode = null;
        this._resume = 'full';
        this._seq = 0;
        this._inFlight = 0;
        this._cancellable = new Gio.Cancellable();

        this._items = new Map();
        for (const profile of PROFILES) {
            const item = this.menu.addAction(profile.label, () => this.setMode(profile.id), profile.icon);
            this._items.set(profile.id, item);
        }

        // Main button: pause, or back to the last running profile
        this.connect('clicked', () => {
            if (this._mode === null)
                this.refresh();
            else
                this.setMode(this._mode === 'pause' ? this._resume : 'pause');
        });

        this._show(null, 'Loading…');
    }

    // Skipped while a call is running: polls must not pile up on a slow link
    refresh() {
        if (this._inFlight === 0)
            this._call('status');
    }

    setMode(mode) {
        this._show(this._state, 'Applying…');
        this._call(mode);
    }

    // Only the latest call updates the tile, so a slow poll never overwrites a change
    _call(arg) {
        const seq = ++this._seq;
        const key = GLib.build_filenamev([GLib.get_home_dir(), '.ssh', 'torrent-mode']);
        const argv = [SSH, '-i', key, '-o', 'IdentitiesOnly=yes', '-o', 'BatchMode=yes',
            '-o', 'ConnectTimeout=5', '-T', TARGET, arg];
        try {
            const proc = Gio.Subprocess.new(argv,
                Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_PIPE);
            this._inFlight++;
            proc.communicate_utf8_async(null, this._cancellable, (p, res) => {
                this._inFlight--;
                let state = null;
                try {
                    const [, stdout, stderr] = p.communicate_utf8_finish(res);
                    // "<profile> <download> <upload>"
                    const [mode, down, up] = stdout.trim().split('\n').pop().split(' ');
                    if (p.get_successful() && mode)
                        state = {mode, down: Number(down) || 0, up: Number(up) || 0};
                    else
                        console.warn(`torrent-mode ${arg}: ${stderr.trim()}`);
                } catch (e) {
                    if (e.matches?.(Gio.IOErrorEnum, Gio.IOErrorEnum.CANCELLED))
                        return;
                    console.warn(`torrent-mode ${arg}: ${e.message}`);
                }
                if (seq === this._seq)
                    this._show(state);
            });
        } catch (e) {
            console.warn(`torrent-mode ${arg}: ${e.message}`);
            this._show(null);
        }
    }

    // Tile: the speeds (the icon tells the profile). Menu header: profile and speeds.
    _show(state, pending = null) {
        this._state = state;
        const mode = state?.mode ?? null;
        this._mode = mode;
        const profile = PROFILES.find(p => p.id === mode);
        if (profile && mode !== 'pause')
            this._resume = mode;

        let subtitle, header;
        if (pending) {
            subtitle = header = pending;
        } else if (mode === null) {
            subtitle = header = 'Server unreachable';
        } else if (mode === 'pause') {
            subtitle = header = profile.name;
        } else {
            subtitle = speeds(state.down, state.up);
            header = `${profile?.name ?? 'Custom limits'} · ${subtitle}`;
        }

        this.subtitle = subtitle;
        this.iconName = profile?.icon ?? DEFAULT_ICON;
        this.checked = mode !== null && mode !== 'pause';
        this.menu.setHeader(this.iconName, 'Torrents', header);
        for (const [id, item] of this._items)
            item.setOrnament(id === mode ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);

        this.emit('mode-changed');
    }

    get mode() {
        return this._mode;
    }

    destroy() {
        this._cancellable.cancel();
        super.destroy();
    }
});

const TorrentIndicator = GObject.registerClass(
class TorrentIndicator extends SystemIndicator {
    constructor() {
        super();

        // Top bar icon only while the torrents are slowed down or paused
        this._icon = this._addIndicator();
        this._icon.visible = false;

        this._toggle = new TorrentToggle();
        this._toggle.connect('mode-changed', () => {
            const mode = this._toggle.mode;
            this._icon.iconName = this._toggle.iconName;
            this._icon.visible = mode !== null && mode !== 'full';
        });
        this.quickSettingsItems.push(this._toggle);

        // Live speeds while the quick settings are open, a slow poll otherwise
        const quickSettings = Main.panel.statusArea.quickSettings;
        this._menuOpenId = quickSettings.menu.connect('open-state-changed', (_menu, open) => {
            if (open)
                this._toggle.refresh();
            this._poll(open ? LIVE_SECONDS : POLL_SECONDS);
        });
        this._pollId = 0;
        this._poll(POLL_SECONDS);
        this._toggle.refresh();
    }

    _poll(seconds) {
        if (this._pollId)
            GLib.source_remove(this._pollId);
        this._pollId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, seconds, () => {
            this._toggle.refresh();
            return GLib.SOURCE_CONTINUE;
        });
    }

    destroy() {
        Main.panel.statusArea.quickSettings.menu.disconnect(this._menuOpenId);
        GLib.source_remove(this._pollId);
        this.quickSettingsItems.forEach(item => item.destroy());
        super.destroy();
    }
});

export default class TorrentModeExtension extends Extension {
    enable() {
        this._indicator = new TorrentIndicator();
        Main.panel.statusArea.quickSettings.addExternalIndicator(this._indicator);
    }

    disable() {
        this._indicator.destroy();
        this._indicator = null;
    }
}
