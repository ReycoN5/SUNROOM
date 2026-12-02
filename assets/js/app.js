/* ==========================================================================
   Sunroom — поведение страницы
   ========================================================================== */
(function () {
  'use strict';

  /* ---------------------------------------------------------------------
     НАСТРОЙКИ

     Когда появится запись через Telegram — впишите ссылку, например:
       book: 'https://t.me/sunroom_nk'
     и все кнопки [data-book] вместо звонка поведут в Telegram.
     Пустая строка = звонок по телефону.
     --------------------------------------------------------------------- */
  var SITE = {
    phone: '+79235037005',
    book: ''
  };

  var doc = document;
  var root = doc.documentElement;
  var reduceMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
  var $ = function (sel, ctx) { return (ctx || doc).querySelector(sel); };
  var $$ = function (sel, ctx) { return Array.prototype.slice.call((ctx || doc).querySelectorAll(sel)); };

  /* ---------- 1. Запись: телефон или Telegram ---------- */
  function initBooking() {
    var href = SITE.book || ('tel:' + SITE.phone);
    var external = /^https?:/.test(href);
    $$('[data-book]').forEach(function (el) {
      el.setAttribute('href', href);
      if (external) {
        el.setAttribute('target', '_blank');
        el.setAttribute('rel', 'noopener');
      }
    });
  }

  /* ---------- 2. Шапка при прокрутке ---------- */
  function initHeader() {
    var hdr = $('#hdr');
    if (!hdr) return;

    var onScroll = function () {
      hdr.classList.toggle('is-scrolled', window.scrollY > 24);
    };
    onScroll();
    window.addEventListener('scroll', onScroll, { passive: true });
  }

  /* ---------- 3. Мобильное меню ---------- */
  function initMenu() {
    var hdr = $('#hdr');
    var nav = $('#nav');
    var burger = $('.burger');
    if (!hdr || !nav || !burger) return;

    var close = function () {
      burger.setAttribute('aria-expanded', 'false');
      burger.setAttribute('aria-label', 'Открыть меню');
      hdr.classList.remove('is-open');
      nav.classList.remove('is-open');
      doc.body.classList.remove('is-locked');
    };

    var open = function () {
      burger.setAttribute('aria-expanded', 'true');
      burger.setAttribute('aria-label', 'Закрыть меню');
      hdr.classList.add('is-open');
      nav.classList.add('is-open');
      doc.body.classList.add('is-locked');
    };

    burger.addEventListener('click', function () {
      var isOpen = burger.getAttribute('aria-expanded') === 'true';
      isOpen ? close() : open();
    });

    nav.addEventListener('click', function (e) {
      if (e.target.closest('a')) close();
    });

    doc.addEventListener('keydown', function (e) {
      if (e.key === 'Escape') close();
    });

    window.addEventListener('resize', function () {
      if (window.innerWidth > 1080) close();
    });
  }

  /* ---------- 4. Подсветка активного пункта ---------- */
  function initSpy() {
    var links = $$('.hdr__nav a');
    if (!links.length || !('IntersectionObserver' in window)) return;

    var map = {};
    var sections = [];
    links.forEach(function (link) {
      var id = link.getAttribute('href');
      var section = id && id.length > 1 ? $(id) : null;
      if (section) {
        map[section.id] = link;
        sections.push(section);
      }
    });

    var visible = {};
    var observer = new IntersectionObserver(function (entries) {
      entries.forEach(function (entry) {
        visible[entry.target.id] = entry.isIntersecting ? entry.intersectionRatio : 0;
      });
      var bestId = null;
      var best = 0;
      Object.keys(visible).forEach(function (id) {
        if (visible[id] > best) { best = visible[id]; bestId = id; }
      });
      links.forEach(function (l) { l.classList.remove('is-active'); });
      if (bestId && map[bestId]) map[bestId].classList.add('is-active');
    }, { rootMargin: '-45% 0px -45% 0px', threshold: [0, .25, .5, 1] });

    sections.forEach(function (s) { observer.observe(s); });
  }

  /* ---------- 5. Появление блоков ---------- */
  function initReveal() {
    var items = $$('[data-reveal]');
    if (!items.length) return;

    if (reduceMotion || !('IntersectionObserver' in window)) {
      items.forEach(function (el) { el.classList.add('is-in'); });
      return;
    }

    var observer = new IntersectionObserver(function (entries) {
      entries.forEach(function (entry) {
        if (entry.isIntersecting) {
          entry.target.classList.add('is-in');
          observer.unobserve(entry.target);
        }
      });
    }, { rootMargin: '0px 0px -8% 0px', threshold: .12 });

    items.forEach(function (el) { observer.observe(el); });
  }

  /* ---------- 6. Лёгкий параллакс пальм ---------- */
  function initParallax() {
    if (reduceMotion || window.innerWidth < 760) return;
    var palms = $$('.hero__palm');
    var hero = $('.hero');
    if (!palms.length || !hero) return;

    var ticking = false;

    var update = function () {
      var rect = hero.getBoundingClientRect();
      if (rect.bottom < 0 || rect.top > window.innerHeight) {
        ticking = false;
        return;
      }
      var progress = Math.max(0, Math.min(1, -rect.top / Math.max(1, rect.height)));
      palms.forEach(function (palm, i) {
        var shift = progress * (i ? -46 : 64);
        palm.style.transform =
          'translate3d(0,' + shift.toFixed(1) + 'px,0)' +
          (i ? ' rotate(158deg)' : ' rotate(-8deg)');
      });
      ticking = false;
    };

    var onScroll = function () {
      if (!ticking) {
        ticking = true;
        window.requestAnimationFrame(update);
      }
    };

    update();
    window.addEventListener('scroll', onScroll, { passive: true });
  }

  /* ---------- 7. Клубная карта ---------- */
  function initClubCard() {
    var grid = $('.clubcard__grid');
    if (!grid) return;

    var cells = $$('.cell', grid);

    grid.addEventListener('click', function (e) {
      var cell = e.target.closest('.cell');
      if (!cell) return;
      var on = cell.getAttribute('aria-pressed') === 'true';
      cell.setAttribute('aria-pressed', on ? 'false' : 'true');
    });

    var reset = $('[data-club-reset]');
    if (reset) {
      reset.addEventListener('click', function () {
        cells.forEach(function (c) {
          if (c.getAttribute('aria-pressed') === 'true') {
            c.setAttribute('aria-pressed', 'false');
          }
        });
      });
    }
  }

  /* ---------- 8. «Сейчас открыто» по Новокузнецку ---------- */
  function initStatus() {
    var box = $('[data-status]');
    if (!box) return;

    var text = $('.status__text', box);
    var OPEN = 10 * 60;   // 10:00
    var CLOSE = 20 * 60;  // 20:00

    function localMinutes() {
      try {
        var parts = new Intl.DateTimeFormat('en-GB', {
          timeZone: 'Asia/Novokuznetsk',
          hour: '2-digit',
          minute: '2-digit',
          hour12: false
        }).formatToParts(new Date());
        var h = 0, m = 0;
        parts.forEach(function (p) {
          if (p.type === 'hour') h = parseInt(p.value, 10);
          if (p.type === 'minute') m = parseInt(p.value, 10);
        });
        return h * 60 + m;
      } catch (err) {
        var now = new Date();
        return now.getHours() * 60 + now.getMinutes();
      }
    }

    function render() {
      var now = localMinutes();
      var open = now >= OPEN && now < CLOSE;
      box.classList.toggle('is-open', open);
      if (text) {
        text.textContent = open
          ? 'Сейчас открыто · до 20:00'
          : (now < OPEN ? 'Сейчас закрыто · откроемся в 10:00' : 'Сейчас закрыто · откроемся завтра в 10:00');
      }
    }

    render();
    window.setInterval(render, 60000);
  }

  /* ---------- 9. Мелочи ---------- */
  function initMisc() {
    var year = $('[data-year]');
    if (year) year.textContent = String(new Date().getFullYear());

    // Плавный переход к якорям с учётом липкой шапки
    doc.addEventListener('click', function (e) {
      var link = e.target.closest('a[href^="#"]');
      if (!link) return;
      var id = link.getAttribute('href');
      if (!id || id === '#') return;
      var target = $(id);
      if (!target) return;

      e.preventDefault();
      var top = target.getBoundingClientRect().top + window.pageYOffset -
        (window.innerWidth > 1080 ? 78 : 64);
      window.scrollTo({ top: top, behavior: reduceMotion ? 'auto' : 'smooth' });

      if (history.replaceState) history.replaceState(null, '', id);
    });
  }

  /* ---------- 10. Форма записи ---------- */
  function initBookModal() {
    var modal = $('#book');
    if (!modal) return;

    var dialog = $('.modal__dialog', modal);
    var form = $('.bookform', modal);
    var done = $('.bookdone', modal);
    var nameI = form.querySelector('[name="name"]');
    var dateI = form.querySelector('[name="date"]');
    var timeI = form.querySelector('[name="time"]');
    var dateField = $('[data-date-field]', modal);
    var timeField = $('[data-time-field]', modal);
    var calBtn = $('[data-cal-toggle]', modal);
    var cal = $('.cal', modal);
    var calLabel = $('[data-cal-label]', modal);
    var calMonth = $('[data-cal-month]', modal);
    var calDays = $('[data-cal-days]', modal);
    var calPrev = $('[data-cal-prev]', modal);
    var calNext = $('[data-cal-next]', modal);
    var slots = $('[data-slots]', modal);
    var timePrev = $('[data-time-prev]', modal);
    var timeNext = $('[data-time-next]', modal);
    var sendBtn = $('[data-book-send]', modal);
    var hint = $('[data-book-hint]', modal);
    var out = $('[data-book-text]', modal);
    var copyBtn = $('[data-copy]', modal);
    var lastFocus = null;

    var pad = function (n) { return (n < 10 ? '0' : '') + n; };
    var iso = function (d) { return d.getFullYear() + '-' + pad(d.getMonth() + 1) + '-' + pad(d.getDate()); };

    var today = new Date();
    today.setHours(0, 0, 0, 0);
    var maxDay = new Date(today.getTime() + 90 * 864e5);
    var MONTHS = ['Январь', 'Февраль', 'Март', 'Апрель', 'Май', 'Июнь',
      'Июль', 'Август', 'Сентябрь', 'Октябрь', 'Ноябрь', 'Декабрь'];
    var cur = new Date(today.getFullYear(), today.getMonth(), 1);

    /* слоты времени: 10:00 – 19:30 */
    for (var m = 600; m <= 1170; m += 30) {
      var slot = doc.createElement('button');
      slot.type = 'button';
      slot.className = 'slot';
      slot.dataset.time = pad(Math.floor(m / 60)) + ':' + pad(m % 60);
      slot.textContent = slot.dataset.time;
      slots.appendChild(slot);
    }

    function open() {
      lastFocus = doc.activeElement;
      modal.classList.add('is-open');
      modal.setAttribute('aria-hidden', 'false');
      doc.body.classList.add('is-locked');
      window.setTimeout(function () { nameI.focus(); }, 130);
    }

    function close() {
      modal.classList.remove('is-open');
      modal.setAttribute('aria-hidden', 'true');
      doc.body.classList.remove('is-locked');
      closeCal();
      if (lastFocus && lastFocus.focus) lastFocus.focus();
    }

    /* ---------- календарь ---------- */
    function setDate(v) {
      dateI.value = v;
      if (!v) {
        calLabel.textContent = 'Выберите дату';
        calLabel.classList.add('is-empty');
        return;
      }
      calLabel.textContent = readDate();
      calLabel.classList.remove('is-empty');
      dateField.classList.remove('is-invalid');
    }

    function renderCal() {
      var y = cur.getFullYear();
      var mo = cur.getMonth();
      calMonth.textContent = MONTHS[mo] + ' ' + y;

      var offset = (new Date(y, mo, 1).getDay() + 6) % 7;
      var total = new Date(y, mo + 1, 0).getDate();

      calDays.innerHTML = '';
      for (var i = 0; i < offset; i++) calDays.appendChild(doc.createElement('span'));

      for (var d = 1; d <= total; d++) {
        var date = new Date(y, mo, d);
        var b = doc.createElement('button');
        b.type = 'button';
        b.className = 'cal__day';
        b.dataset.iso = iso(date);
        b.textContent = d;

        if (date < today || date > maxDay) b.disabled = true;
        if (iso(date) === iso(today)) b.classList.add('is-today');
        if (iso(date) === dateI.value) b.classList.add('is-sel');

        calDays.appendChild(b);
      }

      calPrev.disabled = y === today.getFullYear() && mo === today.getMonth();
      calNext.disabled = y === maxDay.getFullYear() && mo === maxDay.getMonth();
    }

    function openCal() {
      var saved = dateI.value ? dateI.value.split('-') : null;
      cur = saved
        ? new Date(+saved[0], +saved[1] - 1, 1)
        : new Date(today.getFullYear(), today.getMonth(), 1);
      renderCal();
      cal.hidden = false;
      calBtn.setAttribute('aria-expanded', 'true');
    }

    function closeCal() {
      cal.hidden = true;
      calBtn.setAttribute('aria-expanded', 'false');
    }

    function shiftMonth(delta) {
      cur = new Date(cur.getFullYear(), cur.getMonth() + delta, 1);
      renderCal();
    }

    calBtn.addEventListener('click', function () {
      if (cal.hidden) openCal(); else closeCal();
    });

    cal.addEventListener('click', function (e) {
      var day = e.target.closest('.cal__day');
      if (day) {
        if (day.disabled) return;
        setDate(day.dataset.iso);
        closeCal();
        calBtn.focus();
        return;
      }
      if (e.target.closest('[data-cal-prev]')) shiftMonth(-1);
      else if (e.target.closest('[data-cal-next]')) shiftMonth(1);
    });

    slots.addEventListener('click', function (e) {
      var s = e.target.closest('.slot');
      if (!s) return;
      timeI.value = s.dataset.time;
      $$('.slot', slots).forEach(function (x) { x.classList.toggle('is-active', x === s); });
      timeField.classList.remove('is-invalid');
      s.scrollIntoView({ behavior: 'smooth', inline: 'center', block: 'nearest' });
    });

    /* карусель времени */
    function syncTimeNav() {
      var max = slots.scrollWidth - slots.clientWidth;
      timePrev.disabled = slots.scrollLeft <= 2;
      timeNext.disabled = slots.scrollLeft >= max - 2;
    }

    function scrollTime(dir) {
      slots.scrollBy({ left: dir * slots.clientWidth, behavior: 'smooth' });
    }

    timePrev.addEventListener('click', function () { scrollTime(-1); });
    timeNext.addEventListener('click', function () { scrollTime(1); });
    slots.addEventListener('scroll', syncTimeNav, { passive: true });
    window.addEventListener('resize', syncTimeNav);

    slots.addEventListener('wheel', function (e) {
      if (Math.abs(e.deltaY) <= Math.abs(e.deltaX)) return;
      var max = slots.scrollWidth - slots.clientWidth;
      if (max <= 0) return;
      var atStart = slots.scrollLeft <= 0 && e.deltaY < 0;
      var atEnd = slots.scrollLeft >= max - 1 && e.deltaY > 0;
      if (atStart || atEnd) return;
      e.preventDefault();
      slots.scrollLeft += e.deltaY;
    }, { passive: false });

    syncTimeNav();
    window.setTimeout(syncTimeNav, 200);

    setDate('');

    doc.addEventListener('click', function (e) {
      var trigger = e.target.closest('[data-book]');
      if (!trigger || modal.contains(trigger)) return;
      e.preventDefault();
      open();
    });

    modal.addEventListener('click', function (e) {
      if (!cal.hidden && !e.target.closest('.picker')) closeCal();
      if (e.target.closest('[data-close]') || e.target === modal) close();
    });

    doc.addEventListener('keydown', function (e) {
      if (!modal.classList.contains('is-open')) return;
      if (e.key === 'Escape') {
        if (!cal.hidden) { closeCal(); calBtn.focus(); return; }
        close();
        return;
      }
      if (e.key !== 'Tab') return;

      var nodes = dialog.querySelectorAll('a[href],button:not([disabled]),input,select,[tabindex]:not([tabindex="-1"])');
      var list = Array.prototype.filter.call(nodes, function (el) { return el.offsetParent !== null; });
      if (!list.length) return;

      var first = list[0];
      var last = list[list.length - 1];
      if (e.shiftKey && doc.activeElement === first) { e.preventDefault(); last.focus(); }
      else if (!e.shiftKey && doc.activeElement === last) { e.preventDefault(); first.focus(); }
    });

    function readDate() {
      if (!dateI.value) return '';
      var p = dateI.value.split('-');
      var d = new Date(+p[0], +p[1] - 1, +p[2]);
      try {
        return new Intl.DateTimeFormat('ru-RU', { weekday: 'short', day: 'numeric', month: 'long' }).format(d);
      } catch (err) { return dateI.value; }
    }

    form.addEventListener('submit', function (e) {
      e.preventDefault();

      var fName = nameI.closest('.field');
      var fDate = dateI.closest('.field');
      var fTime = timeI.closest('.field');

      var okName = nameI.value.trim().length >= 2;
      var okDate = !!dateI.value;
      var okTime = !!timeI.value;

      fName.classList.toggle('is-invalid', !okName);
      fDate.classList.toggle('is-invalid', !okDate);
      fTime.classList.toggle('is-invalid', !okTime);

      if (!okName) { nameI.focus(); return; }
      if (!okDate) { if (cal.hidden) openCal(); calBtn.focus(); return; }
      if (!okTime) { slots.querySelector('.slot').focus(); return; }

      var text = 'Запись в Sunroom\n' +
        'Имя: ' + nameI.value.trim() + '\n' +
        'Дата: ' + readDate() + '\n' +
        'Время: ' + timeI.value;

      out.textContent = text;

      var isTg = /^https?:\/\/(t\.me|telegram\.me)\//i.test(SITE.book);
      if (isTg) {
        sendBtn.hidden = false;
        sendBtn.setAttribute('href', SITE.book +
          (SITE.book.indexOf('?') > -1 ? '&' : '?') + 'text=' + encodeURIComponent(text));
        sendBtn.setAttribute('target', '_blank');
        sendBtn.setAttribute('rel', 'noopener');
        hint.textContent = 'Откройте Telegram и отправьте сообщение — администратор подтвердит время.';
      } else {
        sendBtn.hidden = true;
        hint.textContent = 'Скопируйте заявку и позвоните — администратор подтвердит время.';
      }

      form.hidden = true;
      done.hidden = false;

      var title = $('.modal__title', done);
      if (title) { title.setAttribute('tabindex', '-1'); title.focus(); }
    });

    if (copyBtn) {
      copyBtn.addEventListener('click', function () {
        var text = out.textContent;
        var original = copyBtn.textContent;

        var flash = function () {
          copyBtn.textContent = 'Скопировано ✓';
          window.setTimeout(function () { copyBtn.textContent = original; }, 1800);
        };

        if (navigator.clipboard && navigator.clipboard.writeText) {
          navigator.clipboard.writeText(text).then(flash, flash);
        } else {
          var ta = doc.createElement('textarea');
          ta.value = text;
          doc.body.appendChild(ta);
          ta.select();
          try { doc.execCommand('copy'); } catch (err) {}
          doc.body.removeChild(ta);
          flash();
        }
      });
    }

    modal.addEventListener('transitionend', function () {
      if (modal.classList.contains('is-open')) return;
      form.reset();
      setDate('');
      timeI.value = '';
      $$('.slot', slots).forEach(function (x) { x.classList.remove('is-active'); });
      slots.scrollLeft = 0;
      syncTimeNav();
      form.hidden = false;
      done.hidden = true;
      $$('.field', form).forEach(function (f) { f.classList.remove('is-invalid'); });
    });

    if (window.location.hash === '#book') open();
  }

  /* ---------- Запуск ---------- */
  function boot() {
    root.classList.add('js-ready');
    initBooking();
    initHeader();
    initMenu();
    initSpy();
    initReveal();
    initParallax();
    initClubCard();
    initStatus();
    initBookModal();
    initMisc();
  }

  if (doc.readyState === 'loading') {
    doc.addEventListener('DOMContentLoaded', boot);
  } else {
    boot();
  }
})();
