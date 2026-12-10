# -*- coding: utf-8 -*-
"""Нумератор изображений: сквозная нумерация 1..n + копирование в одну папку."""
import os, re, csv, shutil, threading, queue, uuid, datetime
import tkinter as tk
from tkinter import ttk, filedialog, messagebox, scrolledtext
try:
    from ctypes import windll
    windll.shcore.SetProcessDpiAwareness(1)
except Exception:
    pass
try:
    from PIL import Image
    HAS_PIL = True
except ImportError:
    HAS_PIL = False

DEFAULT_EXTS = ", ".join("""
jpg jpeg jpe jfif pjpeg pjp png apng gif bmp dib tif tiff webp avif avifs
heic heif hif ico cur svg svgz tga pcx ppm pgm pbm pnm jp2 j2k jpf jpx
jxl hdr exr dds psd psb eps ai dng cr2 cr3 nef nrw arw srf sr2 orf rw2
raf pef 3fr fff iiq k25 kdc mos mrw x3f erf mef raw
""".split())
NUM_RE = re.compile(r"^\d+$")
SKIP_NAMES = {"desktop.ini", "thumbs.db"}
TMP_PREFIX = ".__rn_"
EXIF_TAGS = (36867, 36868, 306)
DT_RE = re.compile(r"(\d{4})[:\-](\d{2})[:\-](\d{2})[ T](\d{2}):(\d{2}):(\d{2})")
HEADERS = {"path", "путь", "папка", "папки", "файл", "файлы",
           "источник", "folder", "file", "source"}

def norm(p):
    return os.path.normcase(os.path.abspath(p))

def natural_key(s):
    return [int(t) if t.isdigit() else t.casefold()
            for t in re.split(r"(\d+)", s)]

def parse_exts(text):
    if not text.strip():
        return None
    out = set()
    for part in text.replace(";", ",").split(","):
        p = part.strip().lstrip("*.").lower()
        if p:
            out.add("." + p)
    return out or None

def exif_dt(path):
    if not HAS_PIL:
        return None
    try:
        with Image.open(path) as im:
            ex = im.getexif()
            if not ex:
                return None
            for tag in EXIF_TAGS:
                val = ex.get(tag)
                if not val:
                    continue
                m = DT_RE.search(str(val).strip())
                if m:
                    try:
                        return datetime.datetime(*map(int, m.groups())).timestamp()
                    except (ValueError, OverflowError, OSError):
                        return None
    except Exception:
        pass
    return None

def date_info(st, path):
    d = exif_dt(path)
    if d is not None:
        return d, "EXIF"
    c = getattr(st, "st_ctime", 0)
    if c and c > 0:
        return c, "создание"
    return st.st_mtime, "изменение"

def load_manifest(path):
    entries, warns, seen = [], [], set()
    base = os.path.dirname(os.path.abspath(path))
    with open(path, "r", encoding="utf-8-sig", newline="") as f:
        sample = f.read(4096)
        f.seek(0)
        try:
            dialect = csv.Sniffer().sniff(sample, delimiters=";,\t|")
        except csv.Error:
            dialect = csv.excel
        rows = list(csv.reader(f, dialect))
    if rows and rows[0] and rows[0][0].strip().strip('"\'').casefold() in HEADERS:
        rows = rows[1:]
    for row in rows:
        if not row:
            continue
        cell = row[0].strip().strip('"\'')
        if not cell or cell.startswith("#"):
            continue
        full = os.path.abspath(cell if os.path.isabs(cell) else os.path.join(base, cell))
        if norm(full) in seen:
            warns.append(f"Дубликат пропущен: {full}")
            continue
        if not (os.path.isdir(full) or os.path.isfile(full)):
            warns.append(f"Не найдено, пропущено: {full}")
            continue
        seen.add(norm(full))
        entries.append(full)
    return entries, warns

def make_item(root, path, rel):
    try:
        st = os.stat(path)
    except OSError:
        return None
    return dict(root=root, folder=os.path.dirname(path), path=path,
                old=os.path.basename(path), rel=rel,
                ext=os.path.splitext(path)[1], st=st,
                num=0, new="", dst="", renamed=False,
                skip_rename=False, status="", dt=0.0, dt_kind="")

def collect(entries, exts, sort_mode, recursive, dest, skip_paths):
    items, errors = [], []
    dest_n = norm(dest)
    def allowed(name, path):
        n = norm(path)
        return not (name.lower() in SKIP_NAMES
                    or name.startswith(TMP_PREFIX)
                    or n in skip_paths
                    or n == dest_n
                    or n.startswith(dest_n + os.sep))
    def sort_bucket(bucket):
        if sort_mode.startswith("Дата съёмки"):
            for r in bucket:
                r["dt"], r["dt_kind"] = date_info(r["st"], r["path"])
            key = lambda r: (r["dt"], natural_key(r["rel"]))
        elif sort_mode.startswith("Дата изменения"):
            key = lambda r: (r["st"].st_mtime, natural_key(r["rel"]))
        elif sort_mode.startswith("Размер"):
            key = lambda r: (r["st"].st_size, natural_key(r["rel"]))
        else:
            key = lambda r: natural_key(r["rel"])
        bucket.sort(key=key)
    for entry in entries:
        bucket = []
        if os.path.isfile(entry):
            if allowed(os.path.basename(entry), entry):
                it = make_item(entry, entry, os.path.basename(entry))
                if it:
                    bucket.append(it)
        elif os.path.isdir(entry):
            if recursive:
                for cur, dirs, files in os.walk(entry, topdown=True, followlinks=False):
                    dirs[:] = sorted(
                        (d for d in dirs
                         if not norm(os.path.join(cur, d)).startswith(dest_n + os.sep)
                         and norm(os.path.join(cur, d)) != dest_n),
                        key=natural_key)
                    for name in sorted(files, key=natural_key):
                        p = os.path.join(cur, name)
                        if allowed(name, p) and (exts is None or
                                os.path.splitext(name)[1].lower() in exts):
                            it = make_item(entry, p, os.path.relpath(p, entry))
                            if it:
                                bucket.append(it)
            else:
                try:
                    with os.scandir(entry) as it:
                        for e in it:
                            if e.is_file() and allowed(e.name, e.path) and (
                                    exts is None or
                                    os.path.splitext(e.name)[1].lower() in exts):
                                r = make_item(entry, e.path, e.name)
                                if r:
                                    bucket.append(r)
                except OSError as ex:
                    errors.append(f"{entry}: {ex}")
        else:
            errors.append(f"Не найдено: {entry}")
        sort_bucket(bucket)
        items.extend(bucket)
    return items, errors

def occupied_numbers(dest):
    occ = set()
    if not os.path.isdir(dest):
        return occ
    try:
        with os.scandir(dest) as it:
            for e in it:
                if e.is_file() and NUM_RE.match(os.path.splitext(e.name)[0]):
                    occ.add(int(os.path.splitext(e.name)[0]))
    except OSError:
        pass
    return occ

def build_plan(items, dest, start, policy):
    occ = set() if policy == "overwrite" else occupied_numbers(dest)
    n, plan = max(1, start), []
    for src in items:
        while n in occ:
            n += 1
        r = dict(src)
        r["num"] = n
        r["new"] = str(n) + r["ext"]
        r["dst"] = os.path.join(dest, r["new"])
        plan.append(r)
        occ.add(n)
        n += 1
    return plan

def mark_rename_conflicts(plan):
    own = {norm(r["path"]) for r in plan}
    for r in plan:
        final = os.path.join(r["folder"], r["new"])
        if os.path.exists(final) and norm(final) not in own:
            r["skip_rename"] = True

def write_csv(dest, plan, skip_paths):
    p, i = os.path.join(dest, "rename_report.csv"), 2
    while os.path.exists(p) or norm(p) in skip_paths:
        p, i = os.path.join(dest, f"rename_report_{i}.csv"), i + 1
    with open(p, "w", newline="", encoding="utf-8-sig") as f:
        w = csv.writer(f, delimiter=";")
        w.writerow(["№", "Строка-источник", "Относительный путь", "Старое имя",
                    "Новое имя", "Источник даты", "Путь назначения",
                    "Переименован на месте", "Статус"])
        for r in plan:
            w.writerow([r["num"], r["root"], r["rel"], r["old"], r["new"],
                        r["dt_kind"], r["dst"],
                        "да" if r["renamed"] else "нет", r["status"] or "OK"])
    return p

def worker(cfg, q):
    try:
        items, errs = collect(cfg["entries"], cfg["exts"], cfg["sort"],
                              cfg["recursive"], cfg["dest"], cfg["skip_paths"])
        for e in errs:
            q.put(("log", "⚠ " + e))
        if not items:
            q.put(("done", False, "Подходящие файлы не найдены"))
            return
        plan = build_plan(items, cfg["dest"], cfg["start"], cfg["policy"])
        if cfg["preview"]:
            q.put(("preview", plan))
            q.put(("done", True, f"Предпросмотр: {len(plan)} файлов (ничего не изменено)"))
            return
        mark_rename_conflicts(plan)
        total = len(plan)
        q.put(("progress", 0, total))
        if cfg["rename_in_place"]:
            temps = []
            try:
                for r in plan:
                    if r["skip_rename"]:
                        q.put(("log", f"⚠ {r['rel']}: имя {r['new']} занято в исходной "
                                      f"папке — на месте оставлено как есть"))
                        continue
                    tmp = os.path.join(r["folder"],
                                       f"{TMP_PREFIX}{uuid.uuid4().hex}{r['ext']}")
                    os.rename(r["path"], tmp)
                    temps.append((tmp, r))
                for tmp, r in temps:
                    final = os.path.join(r["folder"], r["new"])
                    os.rename(tmp, final)
                    r["path"], r["renamed"] = final, True
            except OSError as ex:
                for tmp, r in temps:
                    try:
                        if os.path.exists(tmp):
                            os.rename(tmp, r["path"])
                    except OSError:
                        pass
                q.put(("done", False, f"Ошибка переименования: {ex}. Изменения откачены."))
                return
        ok = 0
        for i, r in enumerate(plan, 1):
            if os.path.exists(r["dst"]) and cfg["policy"] != "overwrite":
                r["status"] = "Пропущено: имя появилось во время работы"
                q.put(("log", f"⚠ {r['new']}: {r['status']}"))
            else:
                try:
                    shutil.copy2(r["path"], r["dst"])
                    r["status"], ok = "OK", ok + 1
                except OSError as ex:
                    r["status"] = f"Ошибка: {ex}"
                    q.put(("log", f"✗ {r['rel']} → {r['new']}: {ex}"))
            q.put(("progress", i, total))
            if i % 25 == 0:
                q.put(("log", f"Обработано {i}/{total}"))
        if cfg["csv"]:
            try:
                q.put(("log", "Отчёт: " + write_csv(cfg["dest"], plan, cfg["skip_paths"])))
            except OSError as ex:
                q.put(("log", f"⚠ Не удалось записать CSV: {ex}"))
        q.put(("log", f"Готово. Скопировано {ok} из {total}."))
        q.put(("done", True, f"Готово: {ok}/{total} → {cfg['dest']}"))
    except Exception as ex:
        q.put(("done", False, f"Сбой: {ex}"))

class App(tk.Tk):
    def __init__(self):
        super().__init__()
        self.title("Нумератор изображений")
        self.geometry("880x760")
        self.minsize(740, 640)
        self.q = queue.Queue()
        self.busy = False
        self.manifest = None
        self.dest_var = tk.StringVar()
        self.start_var = tk.StringVar(value="1")
        self.ext_var = tk.StringVar(value=DEFAULT_EXTS)
        self.sort_var = tk.StringVar(value="Имя (естественная)")
        self.rec_var = tk.BooleanVar(value=True)
        self.rename_var = tk.BooleanVar(value=False)
        self.csv_var = tk.BooleanVar(value=True)
        self.policy_var = tk.StringVar(value="free")
        self.status_var = tk.StringVar(value="Готово")
        self.exif_var = tk.StringVar(
            value="EXIF: доступен (Pillow)" if HAS_PIL
                  else "EXIF: недоступен → дата создания файла")
        self.build_ui()
        self.after(100, self.poll)

    def build_ui(self):
        f = ttk.Frame(self, padding=10)
        f.pack(fill=tk.BOTH, expand=True)
        g = ttk.LabelFrame(f, text=" 1. Источники: папки и/или файлы "
                                  "(порядок строк = порядок нумерации) ", padding=8)
        g.pack(fill=tk.BOTH, expand=False)
        self.lst = tk.Listbox(g, height=7, selectmode=tk.EXTENDED, activestyle="dotbox")
        self.lst.pack(side=tk.LEFT, fill=tk.BOTH, expand=True)
        sb = ttk.Scrollbar(g, command=self.lst.yview)
        sb.pack(side=tk.LEFT, fill=tk.Y)
        self.lst.config(yscrollcommand=sb.set)
        bar = ttk.Frame(g)
        bar.pack(side=tk.LEFT, fill=tk.Y, padx=(8, 0))
        for txt, cmd in [("Добавить папку…", self.add_dir),
                         ("Добавить файлы…", self.add_files),
                         ("Загрузить CSV…", self.add_csv),
                         ("Удалить", self.remove), ("Очистить", self.clear),
                         ("↑ выше", lambda: self.move(-1)),
                         ("↓ ниже", lambda: self.move(1))]:
            ttk.Button(bar, text=txt, command=cmd, width=17).pack(pady=2)
        g2 = ttk.LabelFrame(f, text=" 2. Папка назначения (всё копируется плоско) ", padding=8)
        g2.pack(fill=tk.X, pady=(10, 0))
        ttk.Entry(g2, textvariable=self.dest_var).pack(side=tk.LEFT, fill=tk.X, expand=True)
        ttk.Button(g2, text="Обзор…", command=self.pick_dest).pack(side=tk.LEFT, padx=(6, 0))
        g3 = ttk.LabelFrame(f, text=" 3. Настройки ", padding=8)
        g3.pack(fill=tk.X, pady=(10, 0))
        g3.columnconfigure(1, weight=1)
        ttk.Label(g3, text="Расширения (пусто = все файлы):").grid(row=0, column=0, sticky=tk.W)
        ttk.Entry(g3, textvariable=self.ext_var).grid(row=0, column=1, columnspan=3,
                                                      sticky=tk.EW, pady=3)
        ttk.Label(g3, text="Сортировка внутри строки:").grid(row=1, column=0, sticky=tk.W, pady=3)
        ttk.Combobox(g3, textvariable=self.sort_var, state="readonly", width=30,
                     values=["Имя (естественная)", "Дата съёмки (EXIF → создание)",
                             "Дата изменения", "Размер"])\
            .grid(row=1, column=1, sticky=tk.W, pady=3)
        ttk.Label(g3, text="Начать с:").grid(row=1, column=2, sticky=tk.E, padx=(12, 4))
        ttk.Spinbox(g3, from_=1, to=999999, textvariable=self.start_var, width=8)\
            .grid(row=1, column=3, sticky=tk.W)
        ttk.Checkbutton(g3, text="Учитывать подпапки (рекурсивно)", variable=self.rec_var)\
            .grid(row=2, column=0, columnspan=2, sticky=tk.W, pady=3)
        ttk.Checkbutton(g3, text="Создавать CSV-отчёт", variable=self.csv_var)\
            .grid(row=2, column=2, columnspan=2, sticky=tk.W, padx=(12, 0))
        ttk.Label(g3, text="Если номер занят:").grid(row=3, column=0, sticky=tk.W, pady=(3, 0))
        ttk.Radiobutton(g3, text="Брать ближайший свободный (не перезаписывать)",
                        variable=self.policy_var, value="free")\
            .grid(row=3, column=1, columnspan=3, sticky=tk.W)
        ttk.Radiobutton(g3, text="Перезаписывать существующие",
                        variable=self.policy_var, value="overwrite")\
            .grid(row=4, column=1, columnspan=3, sticky=tk.W)
        ttk.Checkbutton(g3, text="Также переименовать файлы в исходных папках "
                                 "(по умолчанию исходники не меняются)",
                        variable=self.rename_var)\
            .grid(row=5, column=0, columnspan=4, sticky=tk.W, pady=(8, 0))
        ttk.Label(g3, textvariable=self.exif_var, foreground="#666")\
            .grid(row=6, column=0, columnspan=4, sticky=tk.W, pady=(4, 0))
        g4 = ttk.Frame(f)
        g4.pack(fill=tk.X, pady=(12, 6))
        self.btn_prev = ttk.Button(g4, text="Предпросмотр", command=lambda: self.start(True))
        self.btn_prev.pack(side=tk.LEFT)
        self.btn_run = ttk.Button(g4, text="▶  Выполнить", command=lambda: self.start(False))
        self.btn_run.pack(side=tk.LEFT, padx=8)
        self.pb = ttk.Progressbar(g4, mode="determinate")
        self.pb.pack(side=tk.LEFT, fill=tk.X, expand=True, padx=8)
        ttk.Label(f, textvariable=self.status_var, anchor=tk.W).pack(fill=tk.X)
        self.logbox = scrolledtext.ScrolledText(f, height=14, state=tk.DISABLED,
                                                font=("Consolas", 9))
        self.logbox.pack(fill=tk.BOTH, expand=True, pady=(6, 0))

    def log(self, msg):
        self.logbox.config(state=tk.NORMAL)
        self.logbox.insert(tk.END, msg + "\n")
        self.logbox.see(tk.END)
        self.logbox.config(state=tk.DISABLED)

    def insert(self, paths):
        have = {norm(p) for p in self.lst.get(0, tk.END)}
        for p in paths:
            if norm(p) not in have:
                self.lst.insert(tk.END, p)
                have.add(norm(p))

    def add_dir(self):
        d = filedialog.askdirectory(title="Папка с изображениями", mustexist=True)
        if d:
            self.insert([os.path.abspath(d)])

    def add_files(self):
        fs = filedialog.askopenfilenames(title="Файлы изображений")
        if fs:
            self.insert([os.path.abspath(p) for p in fs])

    def add_csv(self):
        p = filedialog.askopenfilename(title="CSV со списком папок/файлов",
                                       filetypes=[("CSV", "*.csv"), ("Все", "*.*")])
        if not p:
            return
        try:
            entries, warns = load_manifest(p)
        except (OSError, csv.Error) as ex:
            messagebox.showerror("CSV", f"Не удалось прочитать: {ex}")
            return
        self.manifest = os.path.abspath(p)
        for w in warns:
            self.log("⚠ " + w)
        if not entries:
            messagebox.showwarning("CSV", "Список пуст или пути не найдены (см. лог).")
            return
        self.lst.delete(0, tk.END)
        self.insert(entries)
        self.log(f"CSV загружен: {len(entries)} строк из {self.manifest}")
        messagebox.showinfo("CSV", f"Загружено строк: {len(entries)}\n"
                                  f"Предупреждений: {len(warns)} (см. лог)")

    def remove(self):
        for i in reversed(self.lst.curselection()):
            self.lst.delete(i)

    def clear(self):
        self.lst.delete(0, tk.END)
        self.manifest = None

    def move(self, delta):
        sel = list(self.lst.curselection())
        items = list(self.lst.get(0, tk.END))
        for i in (sel if delta < 0 else reversed(sel)):
            j = i + delta
            if 0 <= j < len(items):
                items[i], items[j] = items[j], items[i]
        self.lst.delete(0, tk.END)
        for x in items:
            self.lst.insert(tk.END, x)
        for i in sel:
            self.lst.selection_set(max(0, min(len(items) - 1, i + delta)))

    def pick_dest(self):
        d = filedialog.askdirectory(title="Куда копировать", mustexist=False)
        if d:
            self.dest_var.set(os.path.abspath(d))

    def start(self, preview):
        if self.busy:
            return
        entries = list(self.lst.get(0, tk.END))
        dest = self.dest_var.get().strip()
        if not entries:
            messagebox.showwarning("Внимание", "Добавьте папку/файлы или загрузите CSV.")
            return
        if not dest:
            messagebox.showwarning("Внимание", "Укажите папку назначения.")
            return
        if norm(dest) in {norm(e) for e in entries if os.path.isdir(e)}:
            messagebox.showwarning("Внимание", "Папка назначения не должна быть "
                                              "одной из исходных.")
            return
        try:
            start = int(self.start_var.get())
            if start < 1:
                raise ValueError
        except ValueError:
            messagebox.showwarning("Внимание", "«Начать с» должно быть ≥ 1.")
            return
        if not preview:
            if not os.path.isdir(dest):
                if not messagebox.askyesno("Создать папку?", f"Создать\n{dest} ?"):
                    return
                os.makedirs(dest, exist_ok=True)
            if self.rename_var.get() and not messagebox.askyesno(
                    "Подтверждение", "Исходные файлы будут ПЕРЕИМЕНОВАНЫ на месте.\n"
                                     "Сначала рекомендуется «Предпросмотр». Продолжить?"):
                return
        skip = {norm(self.manifest)} if self.manifest else set()
        cfg = dict(entries=entries, dest=dest, exts=parse_exts(self.ext_var.get()),
                   sort=self.sort_var.get(), start=start, recursive=self.rec_var.get(),
                   policy=self.policy_var.get(), skip_paths=skip,
                   rename_in_place=self.rename_var.get() and not preview,
                   csv=self.csv_var.get() and not preview, preview=preview)
        self.busy = True
        self.btn_run.config(state=tk.DISABLED)
        self.btn_prev.config(state=tk.DISABLED)
        self.pb.config(value=0)
        self.status_var.set("Работаю…" if not preview else "Предпросмотр…")
        self.log(f"\n=== {'ПРЕДПРОСМОТР' if preview else 'ЗАПУСК'} === | строк: {len(entries)}"
                 f" | подпапки: {'да' if cfg['recursive'] else 'нет'}"
                 f" | сортировка: {cfg['sort']}"
                 f" | режим: {'перезапись' if cfg['policy']=='overwrite' else 'ближайший свободный'}")
        threading.Thread(target=worker, args=(cfg, self.q), daemon=True).start()

    def show_preview(self, plan):
        self.log(f"Файлов: {len(plan)} | номера: {plan[0]['num']}…{plan[-1]['num']}")
        for r in plan[:40]:
            extra = f"  [{r['dt_kind']}]" if r["dt_kind"] else ""
            self.log(f"  {r['num']:>6}. {r['rel']}  →  {r['new']}{extra}")
        if len(plan) > 40:
            self.log(f"  … и ещё {len(plan) - 40}")

    def poll(self):
        try:
            while True:
                m = self.q.get_nowait()
                if m[0] == "log":
                    self.log(m[1])
                elif m[0] == "progress":
                    self.pb.config(maximum=m[2], value=m[1])
                elif m[0] == "preview":
                    self.show_preview(m[1])
                elif m[0] == "done":
                    self.finish(m[1], m[2])
        except queue.Empty:
            pass
        self.after(100, self.poll)

    def finish(self, ok, msg):
        self.busy = False
        self.btn_run.config(state=tk.NORMAL)
        self.btn_prev.config(state=tk.NORMAL)
        self.status_var.set(msg)
        self.log("=== " + msg + " ===")
        if not ok:
            messagebox.showerror("Ошибка", msg)
        elif not msg.startswith("Предпросмотр"):
            messagebox.showinfo("Готово", msg)

if __name__ == "__main__":
    App().mainloop()