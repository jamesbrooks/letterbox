(() => {
  const post = (message) => window.webkit.messageHandlers.composer.postMessage(message);
  const root = document.getElementById('editor');
  const stripped = ['script', 'iframe', 'frame', 'object', 'embed', 'form', 'input', 'button', 'textarea', 'select', 'meta', 'link', 'base'];
  const sanitize = (html) => {
    const template = document.createElement('template');
    template.innerHTML = html;
    template.content.querySelectorAll(stripped.join(',')).forEach((node) => node.remove());
    template.content.querySelectorAll('*').forEach((node) => {
      for (const attribute of [...node.attributes]) {
        const name = attribute.name.toLowerCase();
        const value = attribute.value.trim().toLowerCase();
        if (name.startsWith('on') || ((name === 'href' || name === 'src') && (value.startsWith('javascript:') || value.startsWith('vbscript:')))) {
          node.removeAttribute(attribute.name);
        }
      }
    });
    return document.importNode(template.content, true);
  };
  const editor = new Squire(root, { blockTag: 'DIV', sanitizeToDOMFragment: sanitize });

  const pastedLooks = ['color', 'background', 'font', 'letter-spacing', 'min-height', 'caret-color'];
  editor.addEventListener('willPaste', ({ detail }) => {
    if (!detail.fragment || detail.html.includes('<!-- squire -->')) return;
    detail.fragment.querySelectorAll('*').forEach((node) => {
      ['color', 'bgcolor', 'background', 'class'].forEach((name) => node.removeAttribute(name));
      const { fontWeight, fontStyle } = node.style;
      pastedLooks.forEach((name) => node.style.removeProperty(name));
      if (fontWeight !== 'normal') node.style.fontWeight = fontWeight;
      if (fontStyle !== 'normal') node.style.fontStyle = fontStyle;
      if (!node.getAttribute('style')) node.removeAttribute('style');
      if (node.nodeName === 'SPAN' && !node.attributes.length) node.replaceWith(...node.childNodes);
    });
  });

  let changeTimer;
  editor.addEventListener('input', () => {
    clearTimeout(changeTimer);
    changeTimer = setTimeout(() => post({ type: 'change' }), 250);
  });

  const reportState = () => {
    const font = editor.getFontInfo() || {};
    post({
      type: 'state',
      bold: editor.hasFormat('B'), italic: editor.hasFormat('I'), underline: editor.hasFormat('U'), strike: editor.hasFormat('S'),
      unorderedList: editor.hasFormat('UL'), orderedList: editor.hasFormat('OL'), quote: editor.hasFormat('BLOCKQUOTE'), link: editor.hasFormat('A'),
      fontFamily: font.fontFamily || '', fontSize: font.fontSize || '', color: font.color || ''
    });
  };
  editor.addEventListener('pathChange', reportState);
  editor.addEventListener('select', reportState);
  editor.addEventListener('cursor', reportState);

  const readFile = (file) => new Promise((resolve) => {
    const reader = new FileReader();
    reader.onload = () => resolve(reader.result);
    reader.readAsDataURL(file);
  });
  const takeFiles = async (files) => {
    for (const file of files) {
      const url = await readFile(file);
      if (file.type.startsWith('image/')) {
        editor.insertImage(url);
      } else {
        post({ type: 'attachment', name: file.name, mimeType: file.type || 'application/octet-stream', data: url });
      }
    }
  };
  editor.addEventListener('pasteImage', (event) => {
    const items = [...event.detail.clipboardData.items].filter((item) => item.type.startsWith('image/'));
    takeFiles(items.map((item) => item.getAsFile()).filter(Boolean));
  });
  document.addEventListener('dragover', (event) => {
    if (event.dataTransfer && [...event.dataTransfer.types].includes('Files')) event.preventDefault();
  }, true);
  document.addEventListener('drop', (event) => {
    const files = [...((event.dataTransfer && event.dataTransfer.files) || [])];
    if (!files.length) return;
    event.preventDefault();
    event.stopPropagation();
    takeFiles(files);
  }, true);

  window.letterbox = {
    setHTML: (html, focus) => { editor.setHTML(html); if (focus) { editor.focus(); editor.moveCursorToStart(); } reportState(); },
    getHTML: () => editor.getHTML(),
    focus: () => editor.focus(),
    theme: (variables) => { for (const [key, value] of Object.entries(variables)) document.documentElement.style.setProperty(key, value); },
    run: (command, argument) => {
      switch (command) {
        case 'bold': editor.hasFormat('B') ? editor.removeBold() : editor.bold(); break;
        case 'italic': editor.hasFormat('I') ? editor.removeItalic() : editor.italic(); break;
        case 'underline': editor.hasFormat('U') ? editor.removeUnderline() : editor.underline(); break;
        case 'strike': editor.hasFormat('S') ? editor.removeStrikethrough() : editor.strikethrough(); break;
        case 'unorderedList': editor.hasFormat('UL') ? editor.removeList() : editor.makeUnorderedList(); break;
        case 'orderedList': editor.hasFormat('OL') ? editor.removeList() : editor.makeOrderedList(); break;
        case 'quote': editor.increaseQuoteLevel(); break;
        case 'unquote': editor.decreaseQuoteLevel(); break;
        case 'align': editor.setTextAlignment(argument); break;
        case 'font': editor.setFontFace(argument || null); break;
        case 'size': editor.setFontSize(argument || null); break;
        case 'color': editor.setTextColor(argument || null); break;
        case 'link': argument ? editor.makeLink(argument) : editor.removeLink(); break;
        case 'image': editor.insertImage(argument); break;
        case 'clearFormatting': editor.removeAllFormatting(); break;
      }
      editor.focus();
      reportState();
    }
  };
  post({ type: 'ready' });
})();
