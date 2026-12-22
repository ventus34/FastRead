enum EPUBReaderScript {
    static let paintPromise = #"""
    new Promise(resolve => {
      let firstFrame, secondFrame;
      const finish = () => {
        clearTimeout(fallback);
        cancelAnimationFrame(firstFrame);
        cancelAnimationFrame(secondFrame);
        resolve();
      };
      // Occluded windows can suspend animation frames. The native snapshot still waits for WebKit updates.
      const fallback = setTimeout(finish, 72);
      firstFrame = requestAnimationFrame(() => { secondFrame = requestAnimationFrame(finish); });
    })
    """#

    static let install = #"""
    const root = document.documentElement;
    const body = document.body || root;
    const style = document.createElementNS(root.namespaceURI, 'style');
    (document.head || root).appendChild(style);
    style.textContent = css;

    let settings, navigationID, lastPosition;
    let isReporting = false;
    let page = 0;
    let pageCount = 1;
    let columns = 1;
    let columnStride = 0;
    let pageStride = 0;
    let left = 0;
    let width = 0;
    let top = 0;
    let height = 0;
    let rtl = false;
    let pageTurn = 0;
    let layoutRevision = 0;
    let scrollTimer, resizeTimer, keyboardTarget;

    const rootStyle = root.style;
    const waitForPaint = () => \#(paintPromise);
    const px = (value) => value + 'px';
    const clamp = (value, min, max) => Math.min(max, Math.max(min, value));
    const maxY = () => Math.max(0, document.scrollingElement.scrollHeight - window.innerHeight);
    const set = (name, value) => rootStyle.setProperty('--fr-' + name, value);
    const paged = () => settings.mode === 'paged';
    const scrolling = () => settings.mode === 'scroll';
    const fixed = () => settings.mode === 'fixed';

    const images = Array.from(document.images || []);
    function decodeImage(image) {
      if (image.loading === 'lazy') image.loading = 'eager';
      return image.decode().catch(() => {});
    }

    function textWalker(includeSVG = false) {
      const excluded = includeSVG ? 'style, script, template, title' : 'style, script, template, title, svg';
      return document.createTreeWalker(body, NodeFilter.SHOW_TEXT, {
        acceptNode(node) {
          return node.data.trim() && !node.parentElement?.closest(excluded)
            ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_REJECT;
        }
      });
    }

    const media = initialSettings.mode === 'fixed' ? [] :
      [...body.querySelectorAll('img, svg')].filter(element => !element.parentElement?.closest('svg'));
    const artwork = media.length === 1 && !textWalker().nextNode() &&
      !body.querySelector('video, audio, object, iframe, canvas, math');

    // Pagination needs dimensions for images in later columns, too.
    if (initialSettings.mode === 'paged' || artwork) {
      await Promise.all(images.filter(image => image.loading === 'lazy').map(decodeImage));
    }

    if (artwork) {
      root.setAttribute('data-fastread-artwork', '');
      media[0].setAttribute('data-fastread-artwork-image', '');
      for (let frame = media[0].parentElement; frame && frame !== body; frame = frame.parentElement) {
        frame.setAttribute('data-fastread-artwork-frame', '');
      }
    }

    if (initialSettings.mode !== 'fixed') {
      // Inline important declarations win over any stylesheet selector. Keep the rest of the inline style.
      for (const element of [root, body, ...body.querySelectorAll('[style]')]) {
        const inlineStyle = element.style;
        if (!inlineStyle) continue;
        if (!element.parentElement?.closest('svg, math')) {
          for (const [property, value] of [['transition-property', 'none'],
                                           ['animation-duration', '0s'], ['animation-delay', '0s']]) {
            if (inlineStyle.getPropertyPriority(property) === 'important') {
              inlineStyle.setProperty(property, value, 'important');
            }
          }
        }
        if (element.namespaceURI !== 'http://www.w3.org/1999/xhtml' || element.closest('svg, math')) continue;
        for (const property of ['color', 'background-color', '-webkit-text-fill-color']) {
          if (inlineStyle.getPropertyPriority(property) === 'important' || property === '-webkit-text-fill-color') {
            inlineStyle.removeProperty(property);
          }
        }
      }
    }

    function showPage(index) {
      page = clamp(index, 0, pageCount - 1);
      const shift = (rtl ? -1 : 1) * page * pageStride;
      set('shift', px(shift));
    }

    function measureLayout() {
      if (fixed()) return;
      const viewportWidth = Math.max(1, root.clientWidth);
      const viewportHeight = window.innerHeight;
      const insetX = Math.min(settings.horizontalMargin, Math.floor(viewportWidth * 0.17));
      top = Math.min(settings.verticalMargin, Math.floor(viewportHeight * 0.18));
      height = Math.max(1, viewportHeight - 2 * top);
      const usableWidth = Math.max(1, viewportWidth - 2 * insetX);
      const gap = clamp(Math.round(settings.horizontalMargin * 0.8), 24, 64);
      columns = paged() && settings.twoColumns && !artwork && usableWidth >= 2 * 280 + gap ? 2 : 1;
      const columnWidth = Math.max(1, Math.floor(artwork ? usableWidth :
        Math.min(settings.maxColumnWidth, (usableWidth - (columns - 1) * gap) / columns)));
      width = columns * columnWidth + (columns - 1) * gap;
      left = (viewportWidth - width) / 2;
      columnStride = columnWidth + gap;
      pageStride = columns * columnStride;

      set('inset-y', px(top));
      set('height', px(height));
      set('width', px(width));
      set('gap', px(gap));
      set('columns', columns);
      set('image-space', px(Math.min(42, Math.floor(height * 0.1))));
      rtl = getComputedStyle(body).direction === 'rtl';
      const overflow = paged() && !artwork ? body.scrollWidth - body.clientWidth : 0;
      // WebKit counts full overflow columns in scrollWidth. Ignore sub-column overhang from a glyph or ornament.
      const overflowColumns = Math.max(0, Math.round(overflow / columnStride));
      pageCount = 1 + Math.ceil(overflowColumns / columns);
      showPage(page);
    }

    function pageOfRect(rect) {
      const flow = body.getBoundingClientRect();
      const distance = rtl ? flow.right - rect.right : rect.left - flow.left;
      // Include part of the gap so that hanging punctuation/negative indents still select their own column.
      const gap = columnStride * columns - width;
      return Math.floor((distance + gap / 2) / pageStride);
    }

    function imagesOnPage(index) {
      return images.filter(image => {
        const rect = image.getBoundingClientRect();
        if (rect.height <= 0 || rect.width <= 0) return false;
        if (paged()) return pageOfRect(rect) === index;
        return rect.bottom > 0 && rect.top < window.innerHeight &&
          rect.right > 0 && rect.left < window.innerWidth;
      });
    }

    function revealRect(rect) {
      if (paged()) {
        showPage(pageOfRect(rect));
      } else {
        window.scrollTo({
          left: fixed() ? Math.max(0, window.scrollX + rect.left - 24) : 0,
          top: Math.max(0, window.scrollY + rect.top - Math.max(0, top - 4)),
          behavior: 'instant'
        });
      }
    }

    function rangeAt(node, offset) {
      const range = document.createRange();
      range.setStart(node, Math.min(offset, node.length - 1));
      range.setEnd(node, Math.min(offset + 1, node.length));
      return range;
    }

    function revealRange(node, offset) {
      const rect = rangeAt(node, offset).getClientRects()[0];
      if (!rect) return false;
      revealRect(rect);
      return true;
    }

    function isVisible(rect) {
      if (rect.height <= 0 || rect.width <= 0) return false;
      if (scrolling()) return rect.bottom > 1 && rect.top < window.innerHeight;
      return rect.right > left + 0.5 && rect.left < left + width - 0.5 &&
        rect.bottom > top && rect.top < top + height;
    }

    function firstVisibleTextOffset() {
      const walker = textWalker();
      const range = document.createRange();
      let total = 0;
      let node;
      while ((node = walker.nextNode())) {
        range.selectNodeContents(node);
        if (Array.from(range.getClientRects()).some(isVisible)) {
          // A single text node can span many columns. Find the first visible character, not the start of the node.
          let low = 1, high = node.length;
          while (low < high) {
            const middle = Math.floor((low + high) / 2);
            range.setEnd(node, middle);
            if (Array.from(range.getClientRects()).some(isVisible)) high = middle;
            else low = middle + 1;
          }
          return total + low - 1;
        }
        total += node.length;
      }
      return null;
    }

    function rangeForTextOffset(offset, length) {
      if (offset < 0) return null;
      const walker = textWalker();
      let node;
      let remaining = offset;
      let startNode = null, startOff = 0;
      let endNode = null, endOff = 0;
      let need = Math.max(1, length);

      while ((node = walker.nextNode())) {
        if (!startNode) {
          if (remaining < node.length) {
            startNode = node;
            startOff = remaining;
            const take = Math.min(need, node.length - startOff);
            need -= take;
            if (need <= 0) {
              endNode = node;
              endOff = startOff + take;
              break;
            }
          } else {
            remaining -= node.length;
          }
        } else {
          const take = Math.min(need, node.length);
          need -= take;
          if (need <= 0) {
            endNode = node;
            endOff = take;
            break;
          }
        }
      }
      if (!startNode) return null;
      if (!endNode) {
        endNode = startNode;
        endOff = startNode.length;
      }
      const range = document.createRange();
      range.setStart(startNode, startOff);
      range.setEnd(endNode, endOff);
      return range;
    }

    function revealTextOffset(offset) {
      if (offset < 0) return false;
      const walker = textWalker();
      let node;
      while ((node = walker.nextNode())) {
        if (offset < node.length) return revealRange(node, offset);
        offset -= node.length;
      }
      return false;
    }

    function clearSearchHighlight() {
      if (window.CSS && CSS.highlights) {
        CSS.highlights.delete('fastread-search');
      }
    }

    function highlightSearchRange(range) {
      if (!range) return;
      if (window.CSS && CSS.highlights && typeof Highlight !== 'undefined') {
        CSS.highlights.set('fastread-search', new Highlight(range));
      } else {
        const sel = window.getSelection();
        if (sel) {
          sel.removeAllRanges();
          sel.addRange(range);
        }
      }
    }

    function mapNormalizedOffsetInNode(rawData, normOffset) {
      // Map an offset in whitespace-collapsed trimmed string back into rawData index
      let rawIdx = 0;
      while (rawIdx < rawData.length && /\s/.test(rawData[rawIdx])) rawIdx++;
      let normCount = 0;
      let inSpace = false;
      while (rawIdx < rawData.length && normCount < normOffset) {
        if (/\s/.test(rawData[rawIdx])) {
          if (!inSpace) {
            normCount++;
            inSpace = true;
          }
        } else {
          normCount++;
          inSpace = false;
        }
        rawIdx++;
      }
      return rawIdx;
    }

    // Mirror EPUBSanitizer's separators around block elements, comments and skipped content.
    // Keep whitespace-only text nodes and <br> boundaries so matches spanning markup retain their order.
    function normalizedDocumentText() {
      const inlineTags = new Set([
        'span', 'em', 'strong', 'i', 'b', 'u', 's', 'sub', 'sup', 'small', 'mark',
        'abbr', 'cite', 'code', 'a', 'ruby', 'rb', 'rt', 'rp', 'bdi', 'bdo', 'wbr',
        'font', 'ins', 'del', 'q', 'dfn', 'var', 'kbd', 'samp'
      ]);
      const skipped = new Set(['script', 'style', 'head', 'template', 'title']);
      const parts = [];
      const runs = [];
      let length = 0;
      let pendingSpace = false;
      const stack = [{ node: body, end: false }];
      while (stack.length) {
        const { node, end } = stack.pop();
        if (node.nodeType === Node.COMMENT_NODE) {
          pendingSpace = true;
        } else if (node.nodeType === Node.ELEMENT_NODE) {
          const tag = node.localName.toLowerCase();
          if (!inlineTags.has(tag)) pendingSpace = true;
          if (!end && !skipped.has(tag)) {
            stack.push({ node, end: true });
            for (let child = node.lastChild; child; child = child.previousSibling) {
              stack.push({ node: child, end: false });
            }
          }
        } else if (node.nodeType === Node.TEXT_NODE || node.nodeType === Node.CDATA_SECTION_NODE) {
          const part = node.data.replace(/\s+/g, ' ').trim();
          if (!part) {
            if (/\s/.test(node.data)) pendingSpace = true;
            continue;
          }
          if (length > 0 && (pendingSpace || /^\s/.test(node.data))) {
            parts.push(' ');
            length++;
          }
          runs.push({ node, start: length, end: length + part.length });
          parts.push(part);
          length += part.length;
          pendingSpace = /\s$/.test(node.data);
        }
      }
      return { plain: parts.join(''), runs };
    }

    function normalizedMatchRange(documentText, index, length) {
      const endIndex = index + length;
      const startRun = documentText.runs.find(r => r.start <= index && index < r.end);
      const endRun = documentText.runs.find(r => r.start < endIndex && endIndex <= r.end);
      if (!startRun || !endRun) return null;
      const range = document.createRange();
      range.setStart(startRun.node, mapNormalizedOffsetInNode(startRun.node.data, index - startRun.start));
      range.setEnd(endRun.node, mapNormalizedOffsetInNode(endRun.node.data, endIndex - endRun.start));
      return range;
    }

    function foldSearchString(str) {
      let folded = '';
      const starts = [];
      const ends = [];
      for (let i = 0; i < str.length; ) {
        const cp = str.codePointAt(i);
        const charLen = cp > 0xFFFF ? 2 : 1;
        const piece = str.slice(i, i + charLen).normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase();
        for (let j = 0; j < piece.length; j++) {
          starts.push(i);
          ends.push(i + charLen);
        }
        folded += piece;
        i += charLen;
      }
      return { folded, starts, ends };
    }

    function revealMatch(needle, occurrence) {
      clearSearchHighlight();
      if (!needle) return false;
      const text = normalizedDocumentText();
      let index = 0;
      let matchLength = needle.length;
      let found = true;
      for (let match = 0; match <= occurrence; match++) {
        index = text.plain.indexOf(needle, index);
        if (index < 0) { found = false; break; }
        if (match < occurrence) index += needle.length;
      }
      if (!found) {
        const foldedNeedle = needle.normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase();
        if (!foldedNeedle) return false;
        const mapped = foldSearchString(text.plain);
        let foldedIndex = 0;
        for (let match = 0; match <= occurrence; match++) {
          foldedIndex = mapped.folded.indexOf(foldedNeedle, foldedIndex);
          if (foldedIndex < 0) return false;
          if (match < occurrence) foldedIndex += foldedNeedle.length;
        }
        index = mapped.starts[foldedIndex];
        matchLength = mapped.ends[foldedIndex + foldedNeedle.length - 1] - index;
      }
      const range = normalizedMatchRange(text, index, matchLength);
      const rect = range?.getClientRects()[0];
      if (!rect) return false;
      revealRect(rect);
      highlightSearchRange(range);
      return true;
    }

    function selectionOffsets(range) {
      // Preserve the text-node coordinate system used by existing reading locators and annotations.
      const walker = textWalker();
      let total = 0, start = null, end = null, node;
      while ((node = walker.nextNode())) {
        if (range.comparePoint(node, node.length) >= 0 && range.comparePoint(node, 0) <= 0) {
          const first = node === range.startContainer ? range.startOffset : 0;
          const last = node === range.endContainer ? range.endOffset : node.length;
          if (last > first) {
            if (start === null) start = total + first;
            end = total + last;
          }
        }
        total += node.length;
      }
      return start === null ? null : { textOffset: start, textLength: end - start };
    }

    const normalizeQuote = quote => quote.replace(/\s+/g, ' ').trim();

    function restoreByQuote(item, documentText) {
      const quote = normalizeQuote(item.quote);
      if (!quote) return null;
      let index = documentText.plain.indexOf(quote);
      let nearest = null, distance = Infinity;
      while (index >= 0) {
        const candidate = normalizedMatchRange(documentText, index, quote.length);
        if (candidate) {
          if (!(item.textOffset >= 0)) return candidate;
          const offset = selectionOffsets(candidate)?.textOffset;
          if (offset !== undefined && Math.abs(offset - item.textOffset) < distance) {
            nearest = candidate;
            distance = Math.abs(offset - item.textOffset);
            if (distance === 0) break;
          }
        }
        index = documentText.plain.indexOf(quote, index + quote.length);
      }
      return nearest;
    }

    function setAnnotations(list) {
      if (!window.CSS || !CSS.highlights || typeof Highlight === 'undefined') return;
      const colors = ['yellow', 'green', 'blue', 'pink'];
      for (const c of colors) CSS.highlights.delete('fastread-hl-' + c);
      if (!Array.isArray(list) || list.length === 0) return;

      const byColor = { yellow: [], green: [], blue: [], pink: [] };
      let documentText;
      for (const item of list) {
        let range = null;
        if (typeof item.textOffset === 'number' && item.textOffset >= 0 && typeof item.textLength === 'number' && item.textLength > 0) {
          range = rangeForTextOffset(item.textOffset, item.textLength);
        }
        // Old annotations could count whitespace excluded from the offset coordinate system.
        if (item.quote && (!range || normalizeQuote(range.toString()) !== normalizeQuote(item.quote))) {
          documentText ??= normalizedDocumentText();
          range = restoreByQuote(item, documentText);
        }
        if (range) {
          const c = colors.includes(item.color) ? item.color : 'yellow';
          byColor[c].push(range);
        }
      }
      for (const c of colors) {
        if (byColor[c].length > 0) {
          CSS.highlights.set('fastread-hl-' + c, new Highlight(...byColor[c]));
        }
      }
    }

    function captureSelection() {
      const sel = window.getSelection();
      if (!sel || sel.rangeCount === 0 || sel.isCollapsed) return null;
      const range = sel.getRangeAt(0);
      const quote = sel.toString().trim();
      if (!quote) return null;

      const offsets = selectionOffsets(range);
      return { quote, textOffset: offsets?.textOffset ?? -1, textLength: offsets?.textLength ?? quote.length };
    }

    function post(event) {
      if (!isReporting || navigationID === undefined) return;
      window.webkit.messageHandlers.fastreadBridge.postMessage({ ...event, navigationID });
    }

    function reportPosition() {
      const progression = scrolling() ? clamp(window.scrollY / Math.max(1, maxY()), 0, 1) :
        (paged() && pageCount > 1 ? page / (pageCount - 1) : 0);
      const offset = fixed() ? null : firstVisibleTextOffset();
      lastPosition = {
        navigationID, progression, offset: offset ?? -1, preferTextOffset: true,
        mediaIndex: offset === null ? media.findIndex(element => isVisible(element.getBoundingClientRect())) : -1
      };
      post({
        event: 'positionChanged', progression, textOffset: offset,
        pageLabel: paged() ? 'Page ' + (page + 1) + '/' + pageCount : '',
        atEnd: paged() ? page + 1 >= pageCount : (scrolling() && window.scrollY >= maxY() - 1)
      });
    }

    function revealAnchor(anchor) {
      if (!anchor) return false;
      const node = document.getElementById(anchor) ||
        document.querySelector('[name="' + CSS.escape(anchor) + '"]');
      const rect = node?.getClientRects()[0];
      if (!rect) return false;
      if (fixed()) node.scrollIntoView();
      else revealRect(rect);
      return true;
    }

    function navigate(position) {
      pageTurn++;
      clearTimeout(scrollTimer);
      keyboardTarget = undefined;
      navigationID = position.navigationID;
      const progression = position.progression ?? 0;
      if (!position.matchText) clearSearchHighlight();
      if (scrolling()) {
        // Cancel an in-flight keyboard animation before restoring an explicit destination.
        window.scrollTo({ top: window.scrollY, left: 0, behavior: 'instant' });
      }

      const revealOffset = (position.preferTextOffset || progression === 0) && position.offset >= 0;
      const visibleImage = media[position.mediaIndex];
      if (!revealAnchor(position.anchor) &&
          !(position.matchText && revealMatch(position.matchText, position.matchOccurrence)) &&
          !(revealOffset && revealTextOffset(position.offset))) {
        if (visibleImage) revealRect(visibleImage.getBoundingClientRect());
        else if (paged()) showPage(Math.round(progression * (pageCount - 1)));
        else window.scrollTo({ top: scrolling() ? maxY() * progression : 0, left: 0, behavior: 'instant' });
      }
      reportPosition();
    }

    function configure(next, target) {
      const needsLayout = !settings || ['mode', 'font', 'fontSize', 'lineHeight', 'paragraphSpacing',
        'horizontalMargin', 'verticalMargin', 'maxColumnWidth', 'alignment', 'hyphens',
        'overridePublisher', 'twoColumns'].some(key => settings[key] !== next[key]);
      settings = next;
      set('background', settings.background);
      set('foreground', settings.foreground);
      set('link', settings.link);
      set('surface', settings.surface);
      set('scheme', settings.colorScheme);
      if (!needsLayout) {
        if (target) navigate(target);
        return;
      }

      root.setAttribute('data-fastread-layout', settings.mode);
      set('font', settings.font);
      set('font-size', px(settings.fontSize));
      set('line-height', settings.lineHeight);
      set('hyphens', settings.hyphens);
      set('alignment', settings.alignment);
      set('paragraph-gap', px(settings.paragraphSpacing));
      root.toggleAttribute('data-fastread-font', !fixed() && Boolean(settings.font));
      root.toggleAttribute('data-fastread-alignment', !fixed() && Boolean(settings.alignment));
      root.toggleAttribute('data-fastread-override', !fixed() && settings.overridePublisher);
      measureLayout();
      navigate(target || lastPosition);
    }

    function frameState() {
      return JSON.stringify([
        navigationID, layoutRevision, page, pageCount, settings.mode, settings.background,
        window.innerWidth, window.innerHeight, window.devicePixelRatio, window.scrollX, window.scrollY,
        root.clientWidth, root.scrollHeight, body.scrollWidth, body.scrollHeight, document.fonts?.status,
        ...media.map(element => {
          const box = element.getBoundingClientRect();
          return [box.x, box.y, box.width, box.height, element.currentSrc, element.naturalWidth, element.complete];
        })
      ]);
    }

    async function prepareFrame(position) {
      const maxAttempts = 8;
      for (let attempt = 0; attempt < maxAttempts; attempt++) {
        if (!fixed()) {
          measureLayout();
          navigate(position);
        }
        const state = frameState();
        await document.fonts?.ready;
        await Promise.all(imagesOnPage(page).map(decodeImage));
        await waitForPaint();
        if (state === frameState() || attempt + 1 >= maxAttempts) return state;
      }
      return frameState();
    }

    async function step(delta, byPage) {
      if (paged()) {
        const turn = ++pageTurn;
        const next = page + delta;
        if (next < 0 || next >= pageCount) post({ event: 'navigateChapter', delta });
        else {
          const nextImages = imagesOnPage(next);
          if (nextImages.length) {
            await Promise.all(nextImages.map(decodeImage));
            if (turn !== pageTurn) return;
          }
          clearSearchHighlight();
          showPage(next);
          reportPosition();
        }
      } else if (scrolling()) {
        const origin = window.scrollY;
        const limit = maxY();
        if ((delta > 0 && origin >= limit - 1) || (delta < 0 && origin <= 1)) {
          post({ event: 'navigateChapter', delta });
          return;
        }
        const distance = Math.max(48, Math.round(window.innerHeight * (byPage ? 0.85 : 0.15)));
        keyboardTarget = clamp((keyboardTarget ?? origin) + delta * distance, 0, limit);
        const reduceMotion = matchMedia('(prefers-reduced-motion: reduce)').matches;
        window.scrollTo({ top: keyboardTarget, left: 0, behavior: reduceMotion ? 'instant' : 'smooth' });
        if (reduceMotion) reportPosition();
      }
    }

    function scheduleRelayout() {
      if (fixed()) return;
      layoutRevision++;
      if (!isReporting || resizeTimer !== undefined) return;
      resizeTimer = setTimeout(() => {
        resizeTimer = undefined;
        measureLayout();
        navigate(lastPosition);
      }, 35);
    }

    document.addEventListener('click', event => {
      const anchor = event.target?.closest?.('a[href]');
      if (!anchor) return;
      const href = anchor.getAttribute('href') || '';
      const epubType = (anchor.getAttribute('epub:type') || '').toLowerCase();
      const role = (anchor.getAttribute('role') || '').toLowerCase();
      const cls = (anchor.className || '').toString().toLowerCase();
      let isFootnote = epubType.includes('noteref') || role === 'doc-noteref' ||
        /footnote|endnote|noteref/.test(cls);

      let inlineText = '';
      const hashIdx = href.indexOf('#');
      let frag = '';
      if (hashIdx >= 0) {
        const rawFrag = href.slice(hashIdx + 1);
        try { frag = decodeURIComponent(rawFrag); } catch { frag = rawFrag; }
      }
      if (frag) {
        const targetEl = document.getElementById(frag);
        if (targetEl) {
          const tType = (targetEl.getAttribute('epub:type') || '').toLowerCase();
          const tRole = (targetEl.getAttribute('role') || '').toLowerCase();
          if (tType.includes('footnote') || tType.includes('endnote') || tRole === 'doc-footnote') {
            isFootnote = true;
          }
          if (isFootnote) {
            inlineText = (targetEl.innerText || targetEl.textContent || '').trim().replace(/\s+/g, ' ');
          }
        }
      }
      if (!isFootnote || !isReporting) return;
      event.preventDefault();
      event.stopPropagation();
      post({
        event: 'footnoteClicked',
        href: anchor.href,
        inlineText
      });
    }, true);

    window.addEventListener('scroll', () => {
      if (!scrolling()) return;
      clearTimeout(scrollTimer);
      scrollTimer = setTimeout(() => {
        keyboardTarget = undefined;
        reportPosition();
      }, 120);
    }, { passive: true });
    window.addEventListener('wheel', () => { keyboardTarget = undefined; }, { passive: true });
    document.addEventListener('focusin', event => {
      if (!paged()) return;
      const rect = event.target.getClientRects?.()[0];
      if (rect && !isVisible(rect)) {
        revealRect(rect);
        reportPosition();
      }
    });
    window.addEventListener('resize', scheduleRelayout);
    window.addEventListener('load', event => {
      if (event.target.localName === 'img' || event.target.localName === 'image') scheduleRelayout();
    }, true);
    document.fonts?.addEventListener('loadingdone', scheduleRelayout);
    window.fastreadReader = {
      configure, navigate, step, prepareFrame, frameState, setAnnotations, captureSelection, clearSearchHighlight,
      didBecomeVisible() {
        isReporting = true;
        reportPosition();
      }
    };
    configure(initialSettings, initialTarget);
    return await prepareFrame(initialTarget);
    """#
}
