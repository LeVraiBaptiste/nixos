// Quick settings tile switching the server's qBittorrent profile through
// `ssh torrent-mode@server <profile>` (modules/nixos/torrent-mode-server.nix).
// The state lives on the server only: it is read again each time the quick settings
// open and every POLL_SECONDS, so every workstation shows the current profile.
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
const DEFAULT_ICON = 'folder-download-symbolic';

const mib = bytes => `${bytes / 1048576} MB/s`;

const PROFILES = [
    {id: 'pause', label: 'Paused', short: 'Paused', icon: 'media-playback-pause-symbolic'},
    {id: 'slow', label: `Very limited (${mib(@slow@)})`, short: `Very limited · ${mib(@slow@)}`, icon: 'power-profile-power-saver-symbolic'},
    {id: 'limited', label: `Limited (${mib(@limited@)})`, short: `Limited · ${mib(@limited@)}`, icon: 'power-profile-balanced-symbolic'},
    {id: 'full', label: 'Unlimited', short: 'Unlimited', icon: DEFAULT_ICON},
];

const TorrentToggle = GObject.registerClass({
    Signals: {'mode-changed': {}},
}, class TorrentToggle extends QuickMenuToggle {
    constructor() {
        super({title: 'Torrents', iconName: DEFAULT_ICON, toggleMode: false});

        this._mode = null;
        this._resume = 'full';
        this._seq = 0;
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

    refresh() {
        this._call('status');
    }

    setMode(mode) {
        this._show(this._mode, 'Applying…');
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
            proc.communicate_utf8_async(null, this._cancellable, (p, res) => {
                let mode = null;
                try {
                    const [, stdout, stderr] = p.communicate_utf8_finish(res);
                    if (p.get_successful())
                        mode = stdout.trim().split('\n').pop();
                    else
                        console.warn(`torrent-mode ${arg}: ${stderr.trim()}`);
                } catch (e) {
                    if (e.matches?.(Gio.IOErrorEnum, Gio.IOErrorEnum.CANCELLED))
                        return;
                    console.warn(`torrent-mode ${arg}: ${e.message}`);
                }
                if (seq === this._seq)
                    this._show(mode);
            });
        } catch (e) {
            console.warn(`torrent-mode ${arg}: ${e.message}`);
            this._show(null);
        }
    }

    _show(mode, pending = null) {
        this._mode = mode;
        const profile = PROFILES.find(p => p.id === mode);
        if (profile && mode !== 'pause')
            this._resume = mode;

        let subtitle;
        if (pending)
            subtitle = pending;
        else if (profile)
            subtitle = profile.short;
        else if (mode === 'custom')
            subtitle = 'Custom limits';
        else
            subtitle = 'Server unreachable';

        this.subtitle = subtitle;
        this.iconName = profile?.icon ?? DEFAULT_ICON;
        this.checked = mode !== null && mode !== 'pause';
        this.menu.setHeader(this.iconName, 'Torrents', subtitle);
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

        const quickSettings = Main.panel.statusArea.quickSettings;
        this._menuOpenId = quickSettings.menu.connect('open-state-changed', (_menu, open) => {
            if (open)
                this._toggle.refresh();
        });
        this._pollId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, POLL_SECONDS, () => {
            this._toggle.refresh();
            return GLib.SOURCE_CONTINUE;
        });
        this._toggle.refresh();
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
