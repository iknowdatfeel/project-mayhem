'use strict';
'require baseclass';
'require dom';
'require ui';
'require uci';
'require mayhem.common as mh';

// text, never markup, from a string child (see mayhem.common)
const E = mh.E;

// Everything but the dashboard opens in a window over it: the server list,
// routing, settings and component updates are pages of their own
// (mayhem/page/*.js) with the usual LuCI forms and the usual Save & Apply.
//
// The window sits under LuCI's modal dialogs, so the dialogs of a page (a
// section's settings, renaming, confirmations, the apply countdown) open over
// it as before. The page name is kept in the address (#servers): a page that
// reloads itself comes back open, Save & Apply ends on the dashboard.

const PAGES = {
	servers: _('Connections'),
	sections: _('Routing'),
	settings: _('Settings'),
	components: _('Component updates')
};

const CSS = `
.mh-sheet-overlay { position:fixed; inset:0; z-index:850; background:rgba(0,0,0,.55); display:flex; align-items:flex-start; justify-content:center; overflow:hidden; }
.mh-sheet { box-sizing:border-box; width:min(1100px, calc(100% - 32px)); max-height:calc(100% - 48px); margin-top:24px; display:flex; flex-direction:column; background:var(--background-color-high, #fff); border:1px solid var(--border-color-low, #ddd); border-radius:6px; box-shadow:0 8px 32px rgba(0,0,0,.35); }
/* Settings: the size of the server list (Add connection) at its tallest,
   one height for every tab, so switching tabs moves nothing. */
.mh-sheet--settings { width:min(var(--mh-settings-fit, 1100px), calc(100% - 32px)); height:min(720px, calc(100% - 48px)); max-width:calc(100% - 32px); }
.mh-sheet--settings .mh-sheet-body { min-width:0; }
.mh-sheet--fit { width:min(var(--mh-settings-fit, 1100px), calc(100% - 32px)); max-height:min(720px, calc(100% - 48px)); }
.mh-sheet-head { display:flex; align-items:center; gap:10px; padding:12px 16px; border-bottom:1px solid var(--border-color-low, #ddd); }
.mh-modal-close { margin-bottom:10px; text-align:right; }
.mh-sheet-head h3 { margin:0; padding:0; flex:1; font-size:120%; border:0; }
.mh-sheet-close { border:0; background:none; color:inherit; cursor:pointer; font-size:20px; line-height:1; padding:4px 8px; opacity:.6; }
.mh-sheet-close:hover { opacity:1; }
.mh-sheet-body { padding:12px 16px; overflow:auto; flex:1 1 auto; min-height:120px; }
.mh-sheet-body .cbi-map > h2 { display:none; }
.mh-sheet-body .cbi-dropdown > ul > li { text-align:left; justify-content:flex-start; }
.mh-sheet-body .cbi-dropdown[empty] > .more { flex-grow:1; text-align:left; align-items:flex-start; padding-left:.5em; }
/* Nothing wider than the window: a long address (a URL, a key) breaks
   anywhere instead of pushing its table or field past the edge (a scroll bar
   sideways: the geo sources of the settings). */
.mh-sheet-body table, .mh-sheet-body .table { max-width:100%; }
.mh-sheet-body .td, .mh-sheet-body td, .mh-sheet-body .cbi-value-field, .mh-sheet-body .cbi-value-description { overflow-wrap:anywhere; }
.mh-sheet-body input:not([type=checkbox]):not([type=radio]), .mh-sheet-body select, .mh-sheet-body textarea { max-width:100%; }
/* LuCI's tables in a window (subscriptions, geo sources): on a narrow
   screen, where a row is a card, the buttons of a row keep their words and
   wrap instead of being cut ("Edi…"). */
@media (max-width: 800px) {
.mh-sheet-body .td.cbi-section-actions > div { flex-wrap:wrap; row-gap:2px; }
.mh-sheet-body .td.cbi-section-actions > div > .btn { flex:1 0 auto; }
}
/* The same for LuCI's dialogs over the dashboard and the windows (a
   section's settings, importing a tunnel, renaming): a field, a file chooser
   or a long address stays inside the dialog. */
#modal_overlay > .modal input:not([type=checkbox]):not([type=radio]), #modal_overlay > .modal select, #modal_overlay > .modal textarea { max-width:100%; }
#modal_overlay > .modal input[type=file] { width:100%; }
#modal_overlay > .modal .td, #modal_overlay > .modal .cbi-value-field, #modal_overlay > .modal .cbi-value-description { overflow-wrap:anywhere; }
#modal_overlay > .modal .right { display:flex; flex-wrap:wrap; justify-content:flex-end; gap:4px; }
#modal_overlay > .modal .right > .btn { margin:0; }
.mh-sheet-notes { padding:10px 16px 0; }
.mh-sheet-notes:empty { display:none; }
.mh-sheet-foot { display:flex; justify-content:flex-end; flex-wrap:wrap; gap:6px; padding:10px 16px; border-top:1px solid var(--border-color-low, #ddd); }
.mh-sheet-foot:empty { display:none; }
.mh-sheet-foot .cbi-page-actions { margin:0; padding:0; border:0; background:none; }
body.mh-sheet-open { overflow:hidden; }
@media (max-width: 600px) {
.mh-sheet { width:100%; max-height:100%; margin-top:0; border-radius:0; }
.mh-sheet--settings { width:100%; height:100%; max-width:100%; }
.mh-sheet--fit { width:100%; max-height:100%; }
.mh-sheet-overlay { align-items:stretch; }
}
`;

let open = null;	// { name, overlay, page, restore }

// Mayhem's config, which the dashboard changes by itself: loaded anew each
// time a page opens (LuCI's network and zone helpers keep their own copy of
// the others).
const CONFIGS = [ 'mayhem' ];

function currentHash() {
	const h = (window.location.hash || '').replace(/^#/, '');

	return PAGES[h] ? h : null;
}

function setHash(name) {
	const url = window.location.href.split('#')[0] + (name ? '#' + name : '');

	try {
		window.history.replaceState(null, '', url);
	}
	catch (e) {}
}

// Forms of the page in the window: what the footer buttons save and reset.
function maps(root) {
	return Array.prototype.slice.call(root.querySelectorAll('.cbi-map'));
}

function defaults(page, body) {
	if (page.handleSave === undefined)
		page.handleSave = () => Promise.all(maps(body).map((m) => dom.callClassMethod(m, 'save')));

	if (page.handleSaveApply === undefined)
		page.handleSaveApply = (ev, mode) => page.handleSave(ev).then(() => ui.changes.apply(mode == '0'));

	if (page.handleReset === undefined)
		page.handleReset = () => Promise.all(maps(body).map((m) => dom.callClassMethod(m, 'reset')));
}

// The same buttons as at the bottom of a LuCI page, for the forms in the window.
function footer(page, body) {
	const readonly = !maps(body).some((m) => {
		const inst = dom.findClassInstance(m);

		return inst && !inst.readonly;
	});
	const out = [];

	if (page.handleReset)
		out.push(E('button', {
			'class': 'btn cbi-button cbi-button-reset',
			'click': ui.createHandlerFn(page, 'handleReset'),
			'disabled': readonly || null
		}, _('Discard changes')));

	if (page.handleSave)
		out.push(E('button', {
			'class': 'btn cbi-button cbi-button-save',
			'click': ui.createHandlerFn(page, 'handleSave'),
			'disabled': readonly || null
		}, _('Save')));

	if (page.handleSaveApply)
		out.push(new ui.ComboButton('0', {
			0: [ _('Save & Apply') ],
			1: [ _('Apply unchecked') ]
		}, {
			classes: {
				0: 'btn cbi-button cbi-button-apply important',
				1: 'btn cbi-button cbi-button-negative important'
			},
			click: ui.createHandlerFn(page, 'handleSaveApply'),
			disabled: readonly || null
		}).render());

	return out;
}

function close() {
	if (!open)
		return;

	const o = open;

	open = null;
	if (o.page && o.page.unload)
		o.page.unload();
	o.restore();
	o.overlay.remove();
	document.body.classList.remove('mh-sheet-open');
	setHash(null);

	if (o.onclose)
		o.onclose();
}

function show(name, onclose) {
	if (!PAGES[name])
		return Promise.resolve();

	// Settings can open another page; preserve the dashboard refresh callback.
	onclose = onclose || (open && open.onclose);
	close();

	const body = E('div', { 'class': 'mh-sheet-body' }, E('p', { 'class': 'spinning' }, _('Loading…')));
	const notes = E('div', { 'class': 'mh-sheet-notes' });
	const foot = E('div', { 'class': 'mh-sheet-foot' });
	const overlay = E('div', { 'class': 'mh-sheet-overlay' }, E('div', { 'class': 'mh-sheet' + (name === 'settings' ? ' mh-sheet--settings' : name === 'servers' ? ' mh-sheet--fit' : ''), 'role': 'dialog', 'aria-label': PAGES[name] }, [
		E('div', { 'class': 'mh-sheet-head' }, [
			E('h3', PAGES[name]),
			E('button', { 'class': 'mh-sheet-close', 'title': _('Close'), 'click': close }, '✕')
		]),
		notes,
		body,
		foot
	]));

	// Notifications go to the top of the page, under the window: while it is
	// open they are moved into it.
	const addNotification = ui.addNotification;

	ui.addNotification = function() {
		const msg = addNotification.apply(this, arguments);

		if (msg && msg.parentNode && open && open.overlay === overlay) {
			notes.insertBefore(msg, notes.firstChild);
			body.scrollTop = 0;
		}

		return msg;
	};

	const keydown = (ev) => {
		if (ev.key === 'Escape' && !document.body.classList.contains('modal-overlay-active'))
			close();
	};

	document.addEventListener('keydown', keydown);

	open = {
		name: name, overlay: overlay, onclose: onclose,
		restore: () => {
			ui.addNotification = addNotification;
			document.removeEventListener('keydown', keydown);
		}
	};

	document.body.appendChild(overlay);
	document.body.classList.add('mh-sheet-open');
	setHash(name);

	const mine = open;

	// LuCI keeps a config it once loaded: the dashboard changes the router's
	// config by itself (deleting a server, a tunnel, a chain), and a page that
	// opens later must not show what was there before.
	uci.unload(CONFIGS);

	return L.require('mayhem.page.' + name).then((page) => {
		if (open !== mine) return;
		mine.page = page;
		defaults(page, body);

		return Promise.resolve(page.load()).then((data) => open === mine ? page.render(data) : null).then((node) => {
			if (open !== mine)
				return;

			dom.content(body, node);
			const dialog = overlay.querySelector('.mh-sheet--settings, .mh-sheet--fit');
			if (dialog && name === 'settings') {
				// As wide as the server list (1100px), wider only for a row of
				// tabs that does not fit in one line; a window narrower than
				// the row wraps them (measured unwrapped).
				const row = body.querySelector('.mh-settings-tabrow');
				const tabs = Array.from(body.querySelectorAll(
					'.mh-settings-tabrow [role="tab"]'));
				if (row && tabs.length) {
					const keep = row.style.flexWrap;
					row.style.flexWrap = 'nowrap';
					const first = tabs[0].getBoundingClientRect();
					const last = tabs[tabs.length - 1].getBoundingClientRect();
					const width = Math.max(Math.ceil(last.right - first.left + 34), 1100);
					row.style.flexWrap = keep;
					dialog.style.setProperty(
						'--mh-settings-fit', width + 'px');
				}
			}
			else if (dialog) {
				// The widest tab at its narrowest without overflow (the table
				// of subscriptions with long URLs), not narrower than 1100px.
				let width = 0;
				body.querySelectorAll('.cbi-map-tabbed > [data-tab]').forEach((pane) => {
					const keep = pane.style.cssText;
					pane.style.cssText = keep + ';display:block;width:min-content';
					width = Math.max(width, Math.ceil(pane.getBoundingClientRect().width));
					pane.style.cssText = keep;
				});
				dialog.style.setProperty('--mh-settings-fit', Math.max(width + 34, 1100) + 'px');
			}
			dom.content(foot, footer(page, body));
		});
	}).catch((e) => {
		if (open === mine)
			dom.content(body, E('div', { 'class': 'alert-message error' }, [ E('p', String((e && e.message) || e)) ]));
	});
}

return baseclass.extend({
	PAGES: PAGES,
	show: show,
	close: close,

	// Is a page open over the dashboard (its polling waits meanwhile)?
	isOpen() {
		return open != null;
	},

	style() {
		return E('style', CSS);
	},

	// The page named in the address, opened again after a reload.
	restore(onclose) {
		const name = currentHash();

		return name ? show(name, onclose) : Promise.resolve();
	},

	// The open page drawn again from the router's config after a change made
	// on it (a key or a tunnel added); the dashboard under it is told when
	// the window closes. Without a window the whole page reloads.
	reload() {
		if (!open) {
			window.location.reload();
			return new Promise(() => {});
		}

		const name = open.name, onclose = open.onclose;

		open.onclose = null;

		return show(name, onclose);
	},

	// A button of the dashboard that opens a page.
	button(opts) {
		return mh.button({ icon: opts.icon, cls: opts.cls, text: opts.text || PAGES[opts.page], click: () => show(opts.page, opts.onclose) });
	}
});
