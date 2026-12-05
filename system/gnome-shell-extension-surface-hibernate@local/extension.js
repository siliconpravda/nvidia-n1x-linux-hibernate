// Adds "Hibernate" under "Suspend" in the Quick Settings power menu.
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

export default class SurfaceHibernate extends Extension {
    enable() {
        this._tries = 0;
        this._add();
    }

    _add() {
        this._timer = 0;
        // The system indicator is created asynchronously at shell start-up.
        const menu = Main.panel.statusArea.quickSettings?._system?._systemItem?.menu;
        if (!menu) {
            if (this._tries++ < 60)
                this._timer = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 1, () => this._add());
            return GLib.SOURCE_REMOVE;
        }
        this._item = new PopupMenu.PopupMenuItem('Hibernate');
        this._item.connect('activate', () => {
            try {
                const proc = Gio.Subprocess.new(['systemctl', 'hibernate'],
                    Gio.SubprocessFlags.STDOUT_SILENCE | Gio.SubprocessFlags.STDERR_PIPE);
                proc.communicate_utf8_async(null, null, (p, res) => {
                    try {
                        const [, , err] = p.communicate_utf8_finish(res);
                        if (!p.get_successful())
                            Main.notifyError('Hibernate failed', (err || 'systemctl hibernate failed').trim());
                    } catch (e) {
                        Main.notifyError('Hibernate failed', e.message);
                    }
                });
            } catch (e) {
                Main.notifyError('Hibernate failed', e.message);
            }
        });
        menu.addMenuItem(this._item, 1);
        return GLib.SOURCE_REMOVE;
    }

    disable() {
        if (this._timer) {
            GLib.source_remove(this._timer);
            this._timer = 0;
        }
        this._item?.destroy();
        this._item = null;
    }
}
