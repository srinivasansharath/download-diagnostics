// Execute the report's real JavaScript without browser or npm dependencies.
// This DOM models the APIs used by the report and hidden/closed ancestors;
// visual layout remains a browser review concern.
'use strict';
const fs = require('node:fs');
const vm = require('node:vm');
const input = JSON.parse(fs.readFileSync(0, 'utf8'));
const ids = new Map();
class Element {
  constructor(tag) {
    this.tagName = tag;
    this.children = [];
    this.parentElement = null;
    this.attributes = {};
    this.hidden = false;
    this.open = false;
    this.style = {};
    this._text = '';
    this.classList = {add: (...names) => {this.className = [this.className || '', ...names].join(' ');}};
  }
  set id(value) {this.attributes.id = value; ids.set(value, this);}
  get id() {return this.attributes.id;}
  set textContent(value) {this._text = String(value); this.children = [];}
  get textContent() {return this._text + this.children.map(child => child.textContent).join('');}
  append(...children) {
    for (const child of children) {
      if (typeof child === 'string') this._text += child;
      else {child.parentElement = this; this.children.push(child);}
    }
  }
  setAttribute(name, value) {
    this.attributes[name] = String(value);
    if (name === 'id') this.id = value;
    if (name === 'hidden' || name === 'open') this[name] = true;
    if (name === 'class') this.className = value;
  }
}
function build(node) {
  const element = new Element(node.tag);
  for (const [key, value] of Object.entries(node.attrs)) element.setAttribute(key, value ?? '');
  for (const child of node.children) element.append(typeof child === 'string' ? child : build(child));
  return element;
}
build(input.tree);
if (input.report) ids.get('report-data').textContent = JSON.stringify(input.report);
const document = {
  getElementById: id => ids.get(id) ?? null,
  createElement: tag => new Element(tag),
  createElementNS: (_namespace, tag) => new Element(tag),
};
const context = vm.createContext({document, window: {print() {}}});
for (const script of input.scripts) vm.runInContext(script, context, {timeout: 1000});
function visible(element) {
  for (let current = element; current; current = current.parentElement) {
    if (current.hidden || current.attributes['aria-hidden'] === 'true' ||
        current.style.display === 'none' || /display\s*:\s*none/i.test(current.attributes.style || '')) return false;
    if (current !== element && current.tagName === 'details' && !current.open) return false;
  }
  return true;
}
function rows(element) {
  const result = [];
  for (const child of element.children) {
    if (child.tagName === 'tr') result.push(child.children.map(cell => cell.textContent));
    else result.push(...rows(child));
  }
  return result;
}
const output = {tables: {}, elements: {}};
for (const [id, element] of ids) {
  if (element.tagName === 'table') output.tables[id] = {visible: visible(element), rows: rows(element)};
  if (['cards', 'chart', 'speed-section'].includes(id)) {
    output.elements[id] = {visible: visible(element), children: element.children.length, text: element.textContent};
  }
}
process.stdout.write(JSON.stringify(output));
