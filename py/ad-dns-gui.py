#!/usr/bin/env python3
"""
ad-dns-gui - minimal DNS editor for Active Directory.

Zones on the left, records on the right. New records go into the empty row at
the bottom. Nothing is written until you hit Save (Ctrl+S); until then, changed
rows are bold and rows marked for deletion (Del) are struck through.

The search fields filter zones by name, and records (Ctrl+F) by name, type and
data. Unsaved rows always stay visible.

Usage:
    ./ad-dns-gui.py                      # Kerberos ticket (kinit), DC via DNS
    ./ad-dns-gui.py -s dc1.example.com   # use a specific DC
    ./ad-dns-gui.py -U admin@EXAMPLE.COM # ask for a password, ignore the ticket

All communication goes through Samba's python bindings, using the same MS-DNSP
RPC calls as "samba-tool dns" and the Windows DNS console. The Data column uses
samba-tool's syntax, so note the field order:
    MX   mail.example.com 10             (server preference)
    SRV  dc1.example.com 389 0 100       (target port priority weight)

Requirements (Debian/Ubuntu):
    apt install python3-samba python3-pyside6.qtwidgets
"""
import argparse
import contextlib
import ipaddress
import sys

from PySide6.QtCore import Qt, QTimer
from PySide6.QtGui import QAction, QColor, QKeySequence
from PySide6.QtWidgets import (
    QAbstractItemView, QApplication, QCheckBox, QComboBox, QDialog,
    QDialogButtonBox, QFormLayout, QHeaderView, QLabel, QLineEdit, QListWidget,
    QMainWindow, QMessageBox, QSplitter, QStyledItemDelegate, QTableWidget,
    QTableWidgetItem, QVBoxLayout, QWidget,
)

from samba import NTSTATUSError, WERRORError, werror
from samba.credentials import AUTO_USE_KERBEROS, MUST_USE_KERBEROS, Credentials
from samba.dcerpc import dnsp, dnsserver, nbt
from samba.dnsserver import record_from_string
from samba.ndr import ndr_pack, ndr_pack_in, ndr_unpack, ndr_unpack_out
from samba.net import Net
from samba.param import LoadParm

CLIENT_VERSION = dnsserver.DNS_CLIENT_VERSION_LONGHORN

# Type -> syntax of the Data column
SYNTAX = {
    "A": "IPv4 address",
    "AAAA": "IPv6 address",
    "CNAME": "target (FQDN)",
    "MX": "server(FQDN) preference",
    "NS": "server (FQDN)",
    "PTR": "target (FQDN)",
    "SRV": "target(FQDN) port priority weight",
    "TXT": 'text, or "string 1" "string 2" ...',
    "SOA": "nameserver email serial refresh retry expire minimumttl",
}
# The SOA can be edited, but neither created nor deleted
NEW_TYPES = [t for t in SYNTAX if t != "SOA"]

TYPE_NAMES = {getattr(dnsp, n): n[len("DNS_TYPE_"):]
              for n in dir(dnsp) if n.startswith("DNS_TYPE_")}


# ---------- Records <-> text ----------

def quote(text):
    """Quote a TXT string such that shlex.split (used by Samba) restores it."""
    return '"%s"' % text.replace("\\", "\\\\").replace('"', '\\"')


def record_type(rec):
    return TYPE_NAMES.get(rec.wType, "TYPE%d" % rec.wType)


def format_data(rec):
    """Render a record's data in the syntax parse_record() understands."""
    rtype, data = record_type(rec), rec.data
    if rtype == "A":
        return data
    if rtype == "AAAA":
        return str(ipaddress.IPv6Address(data))
    if rtype in ("CNAME", "NS", "PTR"):
        return data.str
    if rtype == "MX":
        return f"{data.nameExchange.str} {data.wPreference}"
    if rtype == "SRV":
        return f"{data.nameTarget.str} {data.wPort} {data.wPriority} {data.wWeight}"
    if rtype == "TXT":
        return " ".join(quote(s.str) for s in data.str)
    if rtype == "SOA":
        return (f"{data.NamePrimaryServer.str} {data.ZoneAdministratorEmail.str} "
                f"{data.dwSerialNo} {data.dwRefresh} {data.dwRetry} "
                f"{data.dwExpire} {data.dwMinimumTtl}")
    return "(not supported)"


def parse_record(rtype, data, old=None):
    """Build a record from text; raises ValueError if the text is invalid.

    TTL, flags and timestamp are taken over from the old record, if any.
    """
    data = data.strip()
    if rtype not in SYNTAX:
        raise ValueError("Please select a record type")
    if not data:
        raise ValueError(f"Data is missing, expected: {SYNTAX[rtype]}")
    if rtype == "A":
        data = str(ipaddress.IPv4Address(data))
    elif rtype == "AAAA":
        data = str(ipaddress.IPv6Address(data))
    elif rtype == "TXT":
        if not data.startswith('"'):
            # Samba would split unquoted text at each space. Take it literally,
            # only split what exceeds the 255 bytes a single string can hold.
            size = 255 if data.isascii() else 63
            data = " ".join(quote(data[i:i + size])
                            for i in range(0, len(data), size))
    else:
        fields = data.split()
        if len(fields) != len(SYNTAX[rtype].replace(" (", "(").split()):
            raise ValueError(f"Expected: {SYNTAX[rtype]}")
        # The server takes targets as absolute, "www" would not mean www.<zone>
        if "." not in fields[0]:
            raise ValueError(f"{fields[0]!r} is not a fully qualified name")
    try:
        rec = record_from_string(rtype, data)
    except OverflowError as e:
        raise ValueError(f"Value out of range: {e}") from e
    if old is not None:
        rec.dwFlags = old.dwFlags
        rec.dwSerial = old.dwSerial
        rec.dwTtlSeconds = old.dwTtlSeconds
        rec.dwTimeStamp = old.dwTimeStamp
    return rec


def normalize_name(name, zone):
    """Make a name relative to its zone, "@" being the zone itself."""
    name = name.strip().rstrip(".")
    if not name:
        raise ValueError("Name is missing (use @ for the zone itself)")
    if any(c.isspace() for c in name):
        raise ValueError("Name must not contain spaces")
    if name.lower() == zone.lower():
        return "@"
    if name.lower().endswith("." + zone.lower()):
        return name[:-len(zone) - 1]
    return name


def error_text(e):
    """Samba errors are (code, message) tuples, only show the message."""
    if isinstance(e, (NTSTATUSError, WERRORError)):
        return str(e.args[1])
    return str(e) or repr(e)


# ---------- Communication ----------

def make_credentials(lp, user=None, password=None):
    """Credentials from user and password, or else from the Kerberos ticket."""
    creds = Credentials()
    creds.guess(lp)
    if user:
        if "@" not in user and "\\" not in user:
            raise ValueError("Please enter the user as user@REALM or DOMAIN\\user")
        creds.parse_string(user)
        creds.set_password(password)
        creds.set_kerberos_state(AUTO_USE_KERBEROS)
    else:
        creds.set_kerberos_state(MUST_USE_KERBEROS)
        try:
            creds.get_named_ccache(lp)
        except RuntimeError as e:
            raise RuntimeError(f"No usable Kerberos ticket: {error_text(e)}") from e
    return creds


class DnsServer:
    """The MS-DNSP calls we need."""

    def __init__(self, server=None, user=None, password=None):
        self.lp = LoadParm()
        # Works without smb.conf, too
        with contextlib.suppress(RuntimeError):
            self.lp.load_default()
        self.creds = make_credentials(self.lp, user, password)
        self.server = server or self._find_dc()
        self._connect()

    def _find_dc(self):
        realm = self.creds.get_realm()
        if not realm or (self.creds.get_principal() or "").count("@") != 1:
            raise ValueError("Please enter a server")
        try:
            dc = Net(creds=self.creds, lp=self.lp).finddc(
                domain=realm.lower(),
                flags=nbt.NBT_SERVER_LDAP | nbt.NBT_SERVER_DS | nbt.NBT_SERVER_WRITABLE)
        except NTSTATUSError as e:
            raise RuntimeError(f"No DC found for {realm}: {error_text(e)}") from e
        return dc.pdc_dns_name

    def _connect(self):
        self.conn = dnsserver.dnsserver(
            f"ncacn_ip_tcp:{self.server}[seal]", self.lp, self.creds)

    def _read(self, func):
        """Run a read-only call; reconnect once if the connection was dropped."""
        try:
            return func()
        except NTSTATUSError:
            self._connect()
            return func()

    def zones(self):
        _, res = self._read(lambda: self.conn.DnssrvComplexOperation2(
            CLIENT_VERSION, 0, self.server, None, "EnumZones",
            dnsserver.DNSSRV_TYPEID_DWORD, dnsserver.DNS_ZONE_REQUEST_PRIMARY))
        return sorted((z.pszZoneName for z in res.ZoneArray
                       if not z.Flags & dnsserver.DNS_RPC_ZONE_AUTOCREATED),
                      key=str.lower)

    def _enum_page(self, zone, node, start_child):
        """One DnssrvEnumRecords2 call, returns (nodes, are there more?).

        Each node is a tuple (label, has children?, records).

        conn.DnssrvEnumRecords2() would raise on ERROR_MORE_DATA and thereby
        lose the partial result, so use the request object directly.
        """
        call = dnsserver.DnssrvEnumRecords2()
        call.in_dwClientVersion = CLIENT_VERSION
        call.in_dwSettingFlags = 0
        call.in_pwszServerName = self.server
        call.in_pszZone = zone
        call.in_pszNodeName = node
        call.in_pszStartChild = start_child
        call.in_wRecordType = dnsp.DNS_TYPE_ALL
        call.in_fSelectFlag = (dnsserver.DNS_RPC_VIEW_AUTHORITY_DATA
                               | dnsserver.DNS_RPC_VIEW_GLUE_DATA)
        call.in_pszFilterStart = None
        call.in_pszFilterStop = None
        reply = self._read(
            lambda: self.conn.request(call.opnum(), ndr_pack_in(call)))
        ndr_unpack_out(call, reply)
        code = call.result[0]
        if code not in (0, werror.WERR_MORE_DATA):
            raise WERRORError(*call.result)
        # The reply's memory is freed along with "call" and accessing it later
        # crashes the interpreter, so return independent copies of the records
        nodes = [(node.dnsNodeName.str, node.dwChildCount > 0,
                  [ndr_unpack(dnsserver.DNS_RPC_RECORD, ndr_pack(rec))
                   for rec in node.records])
                 for node in (call.out_pBuffer.rec if call.out_pBuffer else [])]
        return nodes, code == werror.WERR_MORE_DATA

    def records(self, zone):
        """Return all records of the zone as a list of (name, record)."""
        found = {}
        todo = ["@"]
        while todo:
            parent = todo.pop()
            seen, start_child, more = set(), None, True
            while more:
                nodes, more = self._enum_page(zone, parent, start_child)
                new = [n for n in nodes if n[0] not in seen]
                if more and not new:
                    raise RuntimeError(f"Server returned an incomplete list for {parent}")
                for label, has_children, records in new:
                    seen.add(label)
                    if not label:  # the parent itself
                        name = parent
                    else:
                        name = label if parent == "@" else f"{label}.{parent}"
                        if has_children:
                            todo.append(name)
                    found[name] = records
                    start_child = label
        return [(name, rec)
                for name in sorted(found, key=lambda n: (n != "@", n.lower()))
                for rec in found[name] if rec.wType != dnsp.DNS_TYPE_TOMBSTONE]

    def _update(self, zone, name, add=None, delete=None):
        bufs = []
        for rec in (add, delete):
            buf = None
            if rec is not None:
                buf = dnsserver.DNS_RPC_RECORD_BUF()
                buf.rec = rec
            bufs.append(buf)
        self.conn.DnssrvUpdateRecord2(
            CLIENT_VERSION, 0, self.server, zone, name, *bufs)

    def add(self, zone, name, rec):
        self._update(zone, name, add=rec)

    def delete(self, zone, name, rec):
        self._update(zone, name, delete=rec)

    def replace(self, zone, old_name, old, name, rec):
        """Records can't be modified, only deleted and created."""
        if name == old_name and rec.wType == old.wType:
            # The server can do both in a single call
            self._update(zone, name, add=rec, delete=old)
            return
        self.delete(zone, old_name, old)
        try:
            self.add(zone, name, rec)
        except Exception as e:
            try:
                self.add(zone, old_name, old)
            except Exception as e2:
                raise RuntimeError(
                    f"{error_text(e)}\nThe old record was DELETED and could not be "
                    f"restored ({error_text(e2)}): {old_name} {record_type(old)} "
                    f"{format_data(old)}") from e
            raise


# ---------- GUI ----------

@contextlib.contextmanager
def busy():
    QApplication.setOverrideCursor(Qt.WaitCursor)
    try:
        yield
    finally:
        QApplication.restoreOverrideCursor()


class LoginDialog(QDialog):
    def __init__(self, server, user, message=""):
        super().__init__()
        self.setWindowTitle("Connect to AD DNS")
        self.dns = None
        self.server = QLineEdit(server or "")
        self.server.setPlaceholderText("DC hostname, empty = find automatically")
        self.server.setMinimumWidth(320)
        self.ticket = QCheckBox("Use existing Kerberos ticket")
        self.user = QLineEdit(user or "")
        self.user.setPlaceholderText("user@REALM or DOMAIN\\user")
        self.password = QLineEdit()
        self.password.setEchoMode(QLineEdit.Password)
        self.message = QLabel(message)
        self.message.setWordWrap(True)
        self.message.setTextFormat(Qt.PlainText)
        self.message.setAlignment(Qt.AlignTop)
        self.message.setMinimumHeight(3 * self.message.fontMetrics().lineSpacing())
        self.ticket.toggled.connect(self.user.setDisabled)
        self.ticket.toggled.connect(self.password.setDisabled)
        buttons = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
        buttons.accepted.connect(self.connect_dns)
        buttons.rejected.connect(self.reject)
        form = QFormLayout(self)
        form.addRow("Server", self.server)
        form.addRow("", self.ticket)
        form.addRow("User", self.user)
        form.addRow("Password", self.password)
        form.addRow(self.message)
        form.addRow(buttons)
        (self.password if user else self.user).setFocus()

    def connect_dns(self):
        user = None if self.ticket.isChecked() else self.user.text().strip()
        if user == "":
            self.message.setText("Please enter a user")
            return
        try:
            with busy():
                self.dns = DnsServer(self.server.text().strip() or None,
                                     user, self.password.text())
        except Exception as e:
            self.message.setText(error_text(e))
            return
        self.accept()


class TypeDelegate(QStyledItemDelegate):
    """Edits the Type column using a dropdown."""

    def createEditor(self, parent, option, index):
        combo = QComboBox(parent)
        combo.addItems(NEW_TYPES)
        combo.activated.connect(lambda: self.commitData.emit(combo))
        combo.activated.connect(lambda: self.closeEditor.emit(combo))
        QTimer.singleShot(0, combo, combo.showPopup)
        return combo

    def setEditorData(self, editor, index):
        editor.setCurrentIndex(max(0, editor.findText(index.data() or "")))

    def setModelData(self, editor, model, index):
        model.setData(index, editor.currentText())


class RecordTable(QTableWidget):
    """The records of one zone, plus an empty row for adding a new one."""
    NAME, TYPE, DATA = range(3)
    ORIGINAL = Qt.UserRole      # on the name item: (name, record) or None
    DELETED = Qt.UserRole + 1   # on the name item: bool

    def __init__(self):
        super().__init__(0, 3)
        self.search = ""
        self.setHorizontalHeaderLabels(["Name", "Type", "Data"])
        self.horizontalHeader().setSectionResizeMode(self.DATA, QHeaderView.Stretch)
        self.setColumnWidth(self.NAME, 260)
        self.verticalHeader().hide()
        self.setWordWrap(False)
        self.setSelectionBehavior(QAbstractItemView.SelectRows)
        self.setItemDelegateForColumn(self.TYPE, TypeDelegate(self))
        self.itemChanged.connect(self._on_changed)
        self.itemClicked.connect(self._on_clicked)

    @contextlib.contextmanager
    def _quiet(self):
        blocked = self.blockSignals(True)
        try:
            yield
        finally:
            self.blockSignals(blocked)
            self.viewport().update()

    def load(self, records):
        with self._quiet():
            self.setRowCount(0)
            self.setRowCount(len(records))
            for row, (name, rec) in enumerate(records):
                self.set_original(row, name, rec)
            self._append_empty()
        self.set_search(self.search)
        self.scrollToTop()

    def set_search(self, text):
        """Only show matching rows, unsaved ones and the empty row."""
        self.search = text.strip().lower()
        for row in range(self.rowCount()):
            self.setRowHidden(row, not (
                row == self.rowCount() - 1
                or any(self.search in t.lower() for t in self.texts(row))
                or self.is_deleted(row) or self.is_changed(row)))

    def clear_records(self):
        with self._quiet():
            self.setRowCount(0)

    def _append_empty(self):
        row = self.rowCount()
        self.insertRow(row)
        for col in range(3):
            self.setItem(row, col, QTableWidgetItem())
        self.item(row, self.NAME).setToolTip("Enter a name to add a record")

    def set_original(self, row, name, rec):
        """Fill a row with a record as it exists on the server."""
        with self._quiet():
            texts = (name, record_type(rec), format_data(rec))
            for col, text in enumerate(texts):
                item = QTableWidgetItem(text)
                if texts[1] not in SYNTAX or (texts[1] == "SOA" and col != self.DATA):
                    item.setFlags(item.flags() & ~Qt.ItemIsEditable)
                self.setItem(row, col, item)
            self.item(row, self.NAME).setData(self.ORIGINAL, (name, rec))
            self.refresh(row)

    def original(self, row):
        return self.item(row, self.NAME).data(self.ORIGINAL)

    def is_deleted(self, row):
        return bool(self.item(row, self.NAME).data(self.DELETED))

    def texts(self, row):
        return tuple(self.item(row, col).text() for col in range(3))

    def is_changed(self, row):
        """Whether the row was edited or is a new record."""
        original = self.original(row)
        if original is None:
            return row < self.rowCount() - 1
        name, rec = original
        return self.texts(row) != (name, record_type(rec), format_data(rec))

    def pending(self):
        return [r for r in range(self.rowCount())
                if self.is_deleted(r) or self.is_changed(r)]

    def refresh(self, row, error=None):
        """Update the row's looks according to its state."""
        with self._quiet():
            original, rtype = self.original(row), self.item(row, self.TYPE).text()
            tip = SYNTAX.get(rtype, "")
            if original:
                tip += f"\nTTL {original[1].dwTtlSeconds}s"
            for col in range(3):
                item = self.item(row, col)
                font = item.font()
                font.setBold(self.is_changed(row))
                font.setStrikeOut(self.is_deleted(row))
                item.setFont(font)
                item.setData(Qt.BackgroundRole, QColor(255, 0, 0, 70) if error else None)
                item.setToolTip(error or tip.strip())

    def _on_changed(self, item):
        row = item.row()
        with self._quiet():
            if row == self.rowCount() - 1:
                if not item.text().strip():
                    return
                if not self.item(row, self.TYPE).text():
                    self.item(row, self.TYPE).setText(NEW_TYPES[0])
                self._append_empty()
        self.refresh(row)

    def _on_clicked(self, item):
        if (item.column() == self.TYPE and item.flags() & Qt.ItemIsEditable
                and self.state() != QAbstractItemView.EditingState):
            self.editItem(item)

    def toggle_delete(self):
        """(Un)mark the selected records for deletion, drop unsaved new ones."""
        # Rows stay selected when the search hides them, leave those alone
        rows = sorted({i.row() for i in self.selectedIndexes()
                       if not self.isRowHidden(i.row())}, reverse=True)
        with self._quiet():
            for row in rows:
                if row == self.rowCount() - 1 or self.item(row, self.TYPE).text() == "SOA":
                    continue
                if self.original(row) is None:
                    self.removeRow(row)
                else:
                    self.item(row, self.NAME).setData(self.DELETED, not self.is_deleted(row))
                    self.refresh(row)

    def finish_editing(self):
        """Commit a cell editor that is still open."""
        if self.state() == QAbstractItemView.EditingState:
            self.setFocus()
            self.setCurrentItem(None)


class MainWindow(QMainWindow):
    def __init__(self, dns):
        super().__init__()
        self.dns = dns
        self.zone = None
        self.setWindowTitle(f"AD DNS - {dns.server}")
        self.resize(1000, 650)

        toolbar = self.addToolBar("Main")
        toolbar.setMovable(False)
        toolbar.setToolButtonStyle(Qt.ToolButtonTextOnly)
        for text, shortcut, handler in (
                ("Save", QKeySequence.Save, self.save),
                ("Delete", QKeySequence.Delete, self.delete),
                ("Reload", QKeySequence.Refresh, self.reload)):
            action = QAction(text, self)
            action.setShortcut(shortcut)
            action.setToolTip(f"{text} ({action.shortcut().toString()})")
            action.triggered.connect(handler)
            toolbar.addAction(action)

        self.zones = QListWidget()
        self.table = RecordTable()
        splitter = QSplitter()
        splitter.setChildrenCollapsible(False)
        self.zone_search = self._add_with_search(
            splitter, self.zones, "Search zones", self.filter_zones)
        self.record_search = self._add_with_search(
            splitter, self.table, "Search records (Ctrl+F)", self.table.set_search)
        find = QAction("Find", self)
        find.setShortcut(QKeySequence.Find)
        find.triggered.connect(self.record_search.setFocus)
        find.triggered.connect(self.record_search.selectAll)
        self.addAction(find)
        splitter.setStretchFactor(1, 1)
        splitter.setSizes([240, 760])
        self.setCentralWidget(splitter)

        with busy():
            self.zones.addItems(dns.zones())
        self.zones.currentTextChanged.connect(self.select_zone)
        self.statusBar().showMessage("Select a zone")

    @staticmethod
    def _add_with_search(splitter, widget, placeholder, handler):
        """Add the widget to the splitter with a search field on top."""
        search = QLineEdit()
        search.setPlaceholderText(placeholder)
        search.setClearButtonEnabled(True)
        search.textChanged.connect(handler)
        box = QWidget()
        layout = QVBoxLayout(box)
        layout.setContentsMargins(0, 0, 0, 0)
        layout.addWidget(search)
        layout.addWidget(widget)
        splitter.addWidget(box)
        return search

    def filter_zones(self, text):
        for row in range(self.zones.count()):
            item = self.zones.item(row)
            item.setHidden(text.strip().lower() not in item.text().lower())

    def show_error(self, title, text):
        box = QMessageBox(QMessageBox.Critical, title, text, QMessageBox.Ok, self)
        box.setTextFormat(Qt.PlainText)
        box.exec()

    def confirm_discard(self):
        """Offer to save pending changes. Returns False to stay here."""
        self.table.finish_editing()
        count = len(self.table.pending())
        if not count:
            return True
        answer = QMessageBox.question(
            self, "Unsaved changes", f"Save {count} change(s) in {self.zone}?",
            QMessageBox.Save | QMessageBox.Discard | QMessageBox.Cancel,
            QMessageBox.Save)
        if answer == QMessageBox.Save:
            return self.save()
        return answer == QMessageBox.Discard

    def select_zone(self, zone):
        if zone == self.zone:
            return
        if self.confirm_discard():
            self.table.clear_records()
            self.record_search.clear()
            self.load_zone(zone)
        else:
            # Only possible once the list is done processing the click
            QTimer.singleShot(0, self._reselect_zone)

    def _reselect_zone(self):
        items = self.zones.findItems(self.zone, Qt.MatchFixedString)
        blocked = self.zones.blockSignals(True)
        self.zones.setCurrentItem(items[0])
        self.zones.blockSignals(blocked)

    def load_zone(self, zone):
        self.zone = zone
        self.table.clear_records()
        self.statusBar().showMessage(f"Loading {zone} ...")
        try:
            with busy():
                records = self.dns.records(zone)
        except Exception as e:
            self.statusBar().showMessage(f"Loading {zone} failed")
            self.show_error(f"Loading {zone} failed", error_text(e))
            return
        self.table.load(records)
        self.statusBar().showMessage(f"{zone}: {len(records)} records")

    def reload(self):
        if self.zone and self.confirm_discard():
            self.load_zone(self.zone)

    def delete(self):
        self.table.toggle_delete()

    def save(self):
        """Write all pending changes. Returns True if everything went well."""
        table = self.table
        table.finish_editing()
        pending = table.pending()
        if not pending:
            return True

        # Validate everything before writing anything
        errors, deletes, edits, adds = [], [], [], []
        for row in pending:
            original = table.original(row)
            if table.is_deleted(row):
                deletes.append((row, original))
                continue
            name, rtype, data = table.texts(row)
            try:
                name = normalize_name(name, self.zone)
                rec = parse_record(rtype, data, original and original[1])
            except ValueError as e:
                table.refresh(row, error=error_text(e))
                errors.append(f"{name} {rtype}: {error_text(e)}")
                continue
            table.refresh(row)
            (edits if original else adds).append((row, original, name, rec))
        if errors:
            self.show_error("Nothing was saved", "\n".join(errors))
            return False

        # Deletes first, so that their names are free for the new records
        jobs = [(row, name, None, lambda n=name, r=rec: self.dns.delete(self.zone, n, r))
                for row, (name, rec) in deletes]
        jobs += [(row, name, rec,
                  lambda o=old, n=name, r=rec: self.dns.replace(self.zone, *o, n, r))
                 for row, old, name, rec in edits]
        jobs += [(row, name, rec, lambda n=name, r=rec: self.dns.add(self.zone, n, r))
                 for row, _, name, rec in adds]
        gone = []
        with busy():
            try:
                self.dns.zones()  # reconnects if we were idle for too long
            except Exception as e:
                errors.append(error_text(e))
                jobs = []
            for row, name, rec, job in jobs:
                try:
                    job()
                except Exception as e:
                    table.refresh(row, error=error_text(e))
                    errors.append(f"{name}: {error_text(e)}")
                else:
                    if rec is None:
                        gone.append(row)
                    else:
                        table.set_original(row, name, rec)
        for row in sorted(gone, reverse=True):
            table.removeRow(row)
        if errors:
            # Keep the failed rows around, so they can be corrected
            self.statusBar().showMessage(f"{len(errors)} change(s) failed")
            self.show_error("Some changes failed", "\n".join(errors))
            return False
        self.load_zone(self.zone)
        self.statusBar().showMessage(f"{self.zone}: {len(pending)} change(s) saved")
        return True

    def closeEvent(self, event):
        event.setAccepted(self.confirm_discard())


def main():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("-s", "--server", help="hostname of the DC (default: find one)")
    parser.add_argument("-U", "--user",
                        help="log in as user@REALM or DOMAIN\\user instead of using a ticket")
    args = parser.parse_args()

    app = QApplication(sys.argv[:1])
    dns, message = None, ""
    if not args.user:
        try:
            dns = DnsServer(args.server)
        except Exception as e:
            message = error_text(e)
    if dns is None:
        dialog = LoginDialog(args.server, args.user, message)
        if not dialog.exec():
            return 1
        dns = dialog.dns
    try:
        window = MainWindow(dns)
    except Exception as e:
        QMessageBox.critical(None, "Listing zones failed", error_text(e))
        return 1
    window.show()
    return app.exec()


if __name__ == "__main__":
    sys.exit(main())
