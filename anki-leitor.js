// =====================================================================
// Leitor de arquivos do Anki (v29-115). Roda como Web Worker, separado da página:
// não enxerga a tela, a sessão nem o banco. Só lê o arquivo e devolve texto puro.
// Nada do arquivo é executado: o HTML dos cards é tratado como texto e removido aqui.
//
//   entrada: postMessage({ arquivo: File })
//   saída:   { ok: true, tipo, comAndamento, cards: [...], recusados: [...] } ou { ok: false, mensagem }
//
// Formatos: .apkg/.colpkg atual (collection.anki21b, zstd), .apkg antigo (collection.anki21/anki2)
// e .txt ("Notas em texto simples"). Tudo é lido com código próprio, sem biblioteca externa.
// =====================================================================
'use strict';

const MAX_COLECAO = 400 * 1024 * 1024;   // coleção descompactada (só texto; as mídias nem são lidas)
const MAX_TXT = 60 * 1024 * 1024;
const MAX_CARDS = 60000;
const MAX_FRENTE = 1000, MAX_VERSO = 2000;

class ErroAnki extends Error {}
function falha(msg) { throw new ErroAnki(msg); }
const utf8 = new TextDecoder('utf-8');

// ===== ZIP =====
// Lê só o índice e o arquivo da coleção. Um .apkg de 1 GB com imagens não é carregado inteiro.
async function lerPedaco(arquivo, ini, fim) { return new Uint8Array(await arquivo.slice(ini, fim).arrayBuffer()); }

async function indiceDoZip(arquivo) {
    const cauda = await lerPedaco(arquivo, Math.max(0, arquivo.size - 65557), arquivo.size);
    const v = new DataView(cauda.buffer);
    let p = cauda.length - 22;
    while (p >= 0 && v.getUint32(p, true) !== 0x06054b50) p--;
    if (p < 0) falha('Este arquivo não é um pacote do Anki ou está incompleto. Exporte de novo e tente outra vez.');
    const tam = v.getUint32(p + 12, true), ini = v.getUint32(p + 16, true);
    if (ini === 0xffffffff || ini + tam > arquivo.size) falha('Este pacote do Anki está incompleto ou é grande demais. Exporte um baralho por vez.');
    const dir = await lerPedaco(arquivo, ini, ini + tam);
    const d = new DataView(dir.buffer);
    const itens = new Map();
    for (let q = 0; q + 46 <= dir.length && d.getUint32(q, true) === 0x02014b50;) {
        const n = d.getUint16(q + 28, true), ex = d.getUint16(q + 30, true), com = d.getUint16(q + 32, true);
        itens.set(utf8.decode(dir.subarray(q + 46, q + 46 + n)), {
            metodo: d.getUint16(q + 10, true), comprimido: d.getUint32(q + 20, true), inicio: d.getUint32(q + 42, true)
        });
        q += 46 + n + ex + com;
    }
    return itens;
}

async function extrairDoZip(arquivo, item) {
    const cab = await lerPedaco(arquivo, item.inicio, item.inicio + 30);
    if (cab.length < 30) falha('O pacote do Anki está incompleto.');
    const v = new DataView(cab.buffer);
    if (v.getUint32(0, true) !== 0x04034b50) falha('O pacote do Anki está danificado.');
    const ini = item.inicio + 30 + v.getUint16(26, true) + v.getUint16(28, true);
    const parte = arquivo.slice(ini, ini + item.comprimido);
    if (item.metodo === 0) {
        if (item.comprimido > MAX_COLECAO) falha('Esta coleção é grande demais. Exporte um baralho por vez.');
        return new Uint8Array(await parte.arrayBuffer());
    }
    if (item.metodo !== 8) falha('O pacote usa uma compactação que não conhecemos. Exporte de novo pelo Anki.');
    let fluxo;
    try { fluxo = parte.stream().pipeThrough(new DecompressionStream('deflate-raw')); }
    catch (e) { falha('Seu navegador é antigo para ler este arquivo. Atualize o navegador ou use outro.'); }
    const leitor = fluxo.getReader(), partes = [];
    let total = 0;
    for (;;) {
        const r = await leitor.read();
        if (r.done) break;
        total += r.value.length;
        if (total > MAX_COLECAO) { leitor.cancel(); falha('Esta coleção é grande demais. Exporte um baralho por vez.'); }
        partes.push(r.value);
    }
    const saida = new Uint8Array(total);
    let o = 0;
    partes.forEach(x => { saida.set(x, o); o += x.length; });
    return saida;
}

// ===== ZSTD (RFC 8878) =====
const LL_BASE = [], LL_BITS = [], ML_BASE = [], ML_BITS = [];
for (let i = 0; i < 16; i++) { LL_BASE.push(i); LL_BITS.push(0); }
LL_BASE.push(16, 18, 20, 22, 24, 28, 32, 40, 48, 64, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, 32768, 65536);
LL_BITS.push(1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16);
for (let i = 0; i < 32; i++) { ML_BASE.push(i + 3); ML_BITS.push(0); }
ML_BASE.push(35, 37, 39, 41, 43, 47, 51, 59, 67, 83, 99, 131, 259, 515, 1027, 2051, 4099, 8195, 16387, 32771, 65539);
ML_BITS.push(1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16);
const LL_PADRAO = [4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1, 1, 2, 2, 2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1];
const ML_PADRAO = [1, 4, 3, 2, 2, 2, 2, 2, 2].concat(new Array(37).fill(1), new Array(7).fill(-1));
const OF_PADRAO = [1, 1, 1, 1, 1, 1, 2, 2, 2].concat(new Array(15).fill(1), new Array(5).fill(-1));
const zErro = () => falha('Não foi possível descompactar a coleção. O arquivo parece danificado: exporte de novo pelo Anki.');
const log2 = n => 31 - Math.clz32(n);

// n bits (até 32) a partir do bit p, na ordem do zstd. Antes do começo do fluxo valem zeros.
function bitsEm(b, ini, p, n) {
    if (n === 0) return 0;
    if (p < 0) { const util = n + p; return util <= 0 ? 0 : bitsEm(b, ini, 0, util) * Math.pow(2, -p); }
    const i = ini + (p >>> 3), s = p & 7;
    if (n <= 24) return (((b[i] | (b[i + 1] << 8) | (b[i + 2] << 16) | (b[i + 3] << 24)) >>> s) & ((1 << n) - 1)) >>> 0;
    let v = 0;
    for (let k = 4; k >= 0; k--) v = v * 256 + (b[i + k] || 0);
    return Math.floor(v / (1 << s)) % Math.pow(2, n);
}
class BitsReversos {
    constructor(b, ini, fim) {
        if (fim <= ini || !b[fim - 1]) zErro();
        this.b = b; this.ini = ini;
        this.p = (fim - ini - 1) * 8 + log2(b[fim - 1]);
    }
    ler(n) { this.p -= n; return bitsEm(this.b, this.ini, this.p, n); }
}

function montarFSE(dist, al) {
    const tam = 1 << al, simb = new Uint8Array(tam), nb = new Uint8Array(tam), base = new Uint16Array(tam), prox = [];
    let alto = tam;
    dist.forEach((c, s) => { prox[s] = c === -1 ? 1 : c; if (c === -1) simb[--alto] = s; });
    const passo = (tam >> 1) + (tam >> 3) + 3;
    let pos = 0;
    dist.forEach((c, s) => {
        for (let i = 0; i < c; i++) {
            simb[pos] = s;
            do { pos = (pos + passo) & (tam - 1); } while (pos >= alto);
        }
    });
    if (pos !== 0) zErro();
    for (let i = 0; i < tam; i++) {
        const x = prox[simb[i]]++;
        nb[i] = al - log2(x);
        base[i] = (x << nb[i]) - tam;
    }
    return { al, simb, nb, base };
}
function lerFSE(b, ini, fim, maxLog, maxSimb) {
    let p = 0;
    const ler = n => { const r = bitsEm(b, ini, p, n); p += n; return r; };
    const al = ler(4) + 5;
    if (al > maxLog) zErro();
    let resto = 1 << al;
    const dist = [];
    while (resto > 0) {
        if (dist.length > maxSimb) zErro();
        const bits = log2(resto + 1) + 1, baixo = (1 << (bits - 1)) - 1, corte = (1 << bits) - 1 - (resto + 1);
        let v = bitsEm(b, ini, p, bits);
        if ((v & baixo) < corte) { p += bits - 1; v &= baixo; }
        else { p += bits; if (v > baixo) v -= corte; }
        const prob = v - 1;
        resto -= Math.abs(prob);
        dist.push(prob);
        if (prob === 0) { let r; do { r = ler(2); for (let i = 0; i < r; i++) dist.push(0); } while (r === 3); }
    }
    const usados = (p + 7) >> 3;
    if (resto !== 0 || dist.length > maxSimb + 1 || ini + usados > fim) zErro();
    return { tabela: montarFSE(dist, al), pos: ini + usados };
}
function lerHuffman(b, ini, fim) {
    const cab = b[ini++], pesos = [];
    let pos;
    if (cab >= 128) {
        const n = cab - 127;
        for (let i = 0; i < n; i++) pesos.push(i & 1 ? b[ini + (i >> 1)] & 15 : b[ini + (i >> 1)] >> 4);
        pos = ini + ((n + 1) >> 1);
    } else {
        pos = ini + cab;
        const f = lerFSE(b, ini, pos, 6, 255), t = f.tabela, r = new BitsReversos(b, f.pos, pos);
        let s1 = r.ler(t.al), s2 = r.ler(t.al);
        for (;;) {
            if (pesos.length > 254) zErro();
            pesos.push(t.simb[s1]); s1 = t.base[s1] + r.ler(t.nb[s1]);
            if (r.p < 0) { pesos.push(t.simb[s2]); break; }
            pesos.push(t.simb[s2]); s2 = t.base[s2] + r.ler(t.nb[s2]);
            if (r.p < 0) { pesos.push(t.simb[s1]); break; }
        }
    }
    if (pos > fim) zErro();
    let soma = 0;
    pesos.forEach(w => { if (w > 12) zErro(); if (w) soma += 1 << (w - 1); });
    if (!soma) zErro();
    const max = log2(soma) + 1, falta = (1 << max) - soma;
    if (max > 11 || (falta & (falta - 1))) zErro();
    pesos.push(log2(falta) + 1);
    const simb = new Uint8Array(1 << max), nb = new Uint8Array(1 << max);
    let i = 0;
    for (let w = 1; w <= max; w++) pesos.forEach((x, s) => {
        if (x !== w) return;
        const q = 1 << (w - 1);
        simb.fill(s, i, i + q); nb.fill(max + 1 - w, i, i + q);
        i += q;
    });
    return { tabela: { max, simb, nb }, pos };
}
function decodificarHuffman(t, b, ini, fim, saida, o, n) {
    const r = new BitsReversos(b, ini, fim), max = t.max;
    let p = r.p;
    for (const alvo = o + n; o < alvo; o++) {
        const x = bitsEm(b, ini, p - max, max);
        saida[o] = t.simb[x]; p -= t.nb[x];
    }
    if (p !== 0) zErro();
}

function descompactarZstd(b) {
    let pos = 0, o = 0, saida = new Uint8Array(Math.min(MAX_COLECAO, Math.max(65536, b.length * 4)));
    const v = new DataView(b.buffer, b.byteOffset, b.byteLength);
    const garantir = n => {
        if (o + n <= saida.length) return;
        if (o + n > MAX_COLECAO) falha('Esta coleção é grande demais. Exporte um baralho por vez.');
        const maior = new Uint8Array(Math.min(MAX_COLECAO, Math.max(o + n, saida.length * 2)));
        maior.set(saida.subarray(0, o)); saida = maior;
    };
    while (pos + 4 <= b.length) {
        const magia = v.getUint32(pos, true);
        if ((magia & 0xfffffff0) >>> 0 === 0x184d2a50) { pos += 8 + v.getUint32(pos + 4, true); continue; }
        if (magia !== 0xfd2fb528) zErro();
        pos += 4;
        const d = b[pos++], unico = (d >> 5) & 1;
        if (!unico) pos++;
        pos += [0, 1, 2, 4][d & 3] + (d >> 6 ? [0, 2, 4, 8][d >> 6] : unico);
        const est = { huf: null, ll: null, of: null, ml: null, rep: [1, 4, 8] }, inicioQuadro = o;
        for (let ultimo = 0; !ultimo;) {
            if (pos + 3 > b.length) zErro();
            const h = b[pos] | (b[pos + 1] << 8) | (b[pos + 2] << 16), tipo = (h >> 1) & 3, tam = h >> 3;
            pos += 3; ultimo = h & 1;
            if (tipo === 3 || (tipo !== 1 && pos + tam > b.length)) zErro();
            if (tipo === 0) { garantir(tam); saida.set(b.subarray(pos, pos + tam), o); o += tam; pos += tam; }
            else if (tipo === 1) { garantir(tam); saida.fill(b[pos++], o, o + tam); o += tam; }
            else { bloco(pos, pos + tam, est, inicioQuadro); pos += tam; }
        }
        if (d & 4) pos += 4;
    }
    return saida.subarray(0, o);

    function bloco(p, fim, est, inicioQuadro) {
        // literais
        const b0 = b[p], tipo = b0 & 3, sf = (b0 >> 2) & 3;
        let lit, n;
        if (tipo < 2) {
            if (!(sf & 1)) { n = b0 >> 3; p += 1; }
            else if (sf === 1) { n = (b0 >> 4) | (b[p + 1] << 4); p += 2; }
            else { n = (b0 >> 4) | (b[p + 1] << 4) | (b[p + 2] << 12); p += 3; }
            if (n > 131072) zErro();
            if (tipo === 0) { lit = b.subarray(p, p + n); p += n; }
            else lit = new Uint8Array(n).fill(b[p++]);
        } else {
            const nb = sf < 2 ? 10 : sf === 2 ? 14 : 18, cab = sf < 2 ? 3 : sf + 2;
            n = bitsEm(b, p, 4, nb);
            const comp = bitsEm(b, p, 4 + nb, nb), f = p + cab + comp;
            p += cab;
            if (n > 131072 || f > fim) zErro();
            if (tipo === 2) { const hf = lerHuffman(b, p, f); est.huf = hf.tabela; p = hf.pos; }
            if (!est.huf) zErro();
            lit = new Uint8Array(n);
            if (sf === 0) decodificarHuffman(est.huf, b, p, f, lit, 0, n);
            else {
                const q = (n + 3) >> 2;
                let ini = p + 6;
                for (let i = 0; i < 4; i++) {
                    const ate = i < 3 ? ini + (b[p + i * 2] | (b[p + i * 2 + 1] << 8)) : f;
                    if (ate > f) zErro();
                    decodificarHuffman(est.huf, b, ini, ate, lit, i * q, i < 3 ? q : n - 3 * q);
                    ini = ate;
                }
            }
            p = f;
        }
        // sequências
        let ns = b[p++];
        if (ns === 255) { ns = b[p] + (b[p + 1] << 8) + 0x7f00; p += 2; }
        else if (ns > 127) ns = ((ns - 128) << 8) + b[p++];
        let l = 0;
        if (ns) {
            const modos = b[p++];
            const tabela = (modo, nome, padrao, alPadrao, maxLog, maxSimb) => {
                if (modo === 0) est[nome] = montarFSE(padrao, alPadrao);
                else if (modo === 1) { if (b[p] > maxSimb) zErro(); est[nome] = { al: 0, simb: [b[p++]], nb: [0], base: [0] }; }
                else if (modo === 2) { const f = lerFSE(b, p, fim, maxLog, maxSimb); est[nome] = f.tabela; p = f.pos; }
                else if (!est[nome]) zErro();
                return est[nome];
            };
            const L = tabela(modos >> 6, 'll', LL_PADRAO, 6, 9, 35);
            const O = tabela((modos >> 4) & 3, 'of', OF_PADRAO, 5, 8, 31);
            const M = tabela((modos >> 2) & 3, 'ml', ML_PADRAO, 6, 9, 52);
            const r = new BitsReversos(b, p, fim), rep = est.rep;
            let sl = r.ler(L.al), so = r.ler(O.al), sm = r.ler(M.al);
            for (let i = 0; i < ns; i++) {
                const co = O.simb[so], cm = M.simb[sm], cl = L.simb[sl];
                const ov = Math.pow(2, co) + r.ler(co);
                const ml = ML_BASE[cm] + r.ler(ML_BITS[cm]), ll = LL_BASE[cl] + r.ler(LL_BITS[cl]);
                let dist;
                if (ov > 3) { dist = ov - 3; rep[2] = rep[1]; rep[1] = rep[0]; rep[0] = dist; }
                else {
                    const k = ov + (ll === 0 ? 1 : 0);
                    dist = k === 1 ? rep[0] : k === 2 ? rep[1] : k === 3 ? rep[2] : rep[0] - 1;
                    if (k > 1) { if (k > 2) rep[2] = rep[1]; rep[1] = rep[0]; rep[0] = dist; }
                }
                garantir(ll + ml);
                if (l + ll > n) zErro();
                for (let k = 0; k < ll; k++) saida[o++] = lit[l++];
                if (dist < 1 || dist > o - inicioQuadro) zErro();
                for (let k = 0; k < ml; k++, o++) saida[o] = saida[o - dist];
                if (i < ns - 1) {
                    sl = L.base[sl] + r.ler(L.nb[sl]);
                    sm = M.base[sm] + r.ler(M.nb[sm]);
                    so = O.base[so] + r.ler(O.nb[so]);
                }
            }
            if (r.p !== 0) zErro();
        }
        garantir(n - l);
        while (l < n) saida[o++] = lit[l++];
    }
}

// ===== SQLite (só leitura, varredura de tabela) =====
class Banco {
    constructor(b) {
        this.b = b; this.v = new DataView(b.buffer, b.byteOffset, b.byteLength);
        if (b.length < 512 || utf8.decode(b.subarray(0, 15)) !== 'SQLite format 3') falha('Não encontramos os cards dentro do arquivo. Exporte de novo pelo Anki.');
        const t = this.v.getUint16(16);
        this.pag = t === 1 ? 65536 : t;
        this.util = this.pag - b[20];
        if (this.pag < 512 || this.util < 480 || this.v.getUint32(56) > 1) this.erro();
        this.tabelas = new Map();
        for (const r of this.linhas(1)) if (r[1] === 'table') this.tabelas.set(r[2], r[4]);
    }
    erro() { falha('A coleção do Anki está danificada. No Anki, use Ferramentas > Verificar banco de dados e exporte de novo.'); }
    tem(nome) { return this.tabelas.has(nome); }
    ler(nome) { if (!this.tem(nome)) this.erro(); return this.linhas(this.tabelas.get(nome)); }
    varint(p) {
        let x = 0;
        for (let i = 0; i < 8; i++) { const c = this.b[p + i]; x = x * 128 + (c & 127); if (c < 128) return [x, p + i + 1]; }
        return [x * 256 + this.b[p + 8], p + 9];
    }
    // Cada linha: [rowid, coluna0, coluna1, ...]
    *linhas(raiz) {
        const pilha = [raiz], vistas = new Set();
        while (pilha.length) {
            const n = pilha.pop();
            if (!(n > 0) || n * this.pag > this.b.length || vistas.has(n)) this.erro();
            vistas.add(n);
            const base = (n - 1) * this.pag, c = base + (n === 1 ? 100 : 0), tipo = this.b[c], qtd = this.v.getUint16(c + 3);
            const interna = tipo === 5 || tipo === 2, indice = tipo === 2 || tipo === 10;
            if (!interna && tipo !== 13 && tipo !== 10) this.erro();
            const filhas = [];
            for (let i = 0; i < qtd; i++) {
                let p = base + this.v.getUint16(c + (interna ? 12 : 8) + i * 2);
                if (p + 4 > this.b.length) this.erro();
                if (interna) { filhas.push(this.v.getUint32(p)); p += 4; if (!indice) continue; }
                let tam, id = 0;
                [tam, p] = this.varint(p);
                if (!indice) [id, p] = this.varint(p);
                yield this.registro(this.conteudo(p, tam, indice), id);
            }
            if (interna) { filhas.push(this.v.getUint32(c + 8)); for (let i = filhas.length - 1; i >= 0; i--) pilha.push(filhas[i]); }
        }
    }
    conteudo(p, tam, indice) {
        const u = this.util, max = indice ? Math.floor((u - 12) * 64 / 255) - 23 : u - 35;
        if (tam <= max) { if (p + tam > this.b.length) this.erro(); return this.b.subarray(p, p + tam); }
        if (tam > this.b.length) this.erro();
        const min = Math.floor((u - 12) * 32 / 255) - 23, k = min + (tam - min) % (u - 4), local = k <= max ? k : min;
        const saida = new Uint8Array(tam);
        saida.set(this.b.subarray(p, p + local));
        let o = local, prox = this.v.getUint32(p + local);
        while (o < tam) {
            if (!prox || prox * this.pag > this.b.length) this.erro();
            const q = (prox - 1) * this.pag, n = Math.min(u - 4, tam - o);
            saida.set(this.b.subarray(q + 4, q + 4 + n), o);
            o += n; prox = this.v.getUint32(q);
        }
        return saida;
    }
    registro(r, id) {
        const leitor = { b: r }, vi = p => Banco.prototype.varint.call(leitor, p), v = new DataView(r.buffer, r.byteOffset, r.byteLength);
        let [fimCab, p] = vi(0), o = fimCab;
        const linha = [id];
        while (p < fimCab) {
            let t; [t, p] = vi(p);
            if (t === 0) linha.push(null);
            else if (t <= 6) {
                const n = [0, 1, 2, 3, 4, 6, 8][t];
                if (o + n > r.length) this.erro();
                let x = v.getInt8(o);
                for (let i = 1; i < n; i++) x = x * 256 + r[o + i];
                linha.push(x); o += n;
            }
            else if (t === 7) { linha.push(v.getFloat64(o)); o += 8; }
            else if (t === 8 || t === 9) linha.push(t - 8);
            else {
                const n = (t - (t & 1 ? 13 : 12)) / 2, parte = r.subarray(o, o + n);
                linha.push(t & 1 ? utf8.decode(parte) : parte); o += n;
            }
        }
        return linha;
    }
}

// Campos de um protobuf: { número: valor }. Só o que interessa (inteiros e textos).
function lerProto(b) {
    const r = {}, leitor = { b };
    for (let p = 0; p < b.length;) {
        let t, x;
        [t, p] = Banco.prototype.varint.call(leitor, p);
        const campo = Math.floor(t / 8), tipo = t % 8;
        if (tipo === 0) {
            x = 0;
            for (let i = 0; ; i++) { const c = b[p++]; if (i < 7) x += (c & 127) * Math.pow(2, 7 * i); if (!(c >= 128)) break; }
        }
        else if (tipo === 2) { let n = 0, m = 1, c; do { c = b[p++]; n += (c & 127) * m; m *= 128; } while (c >= 128); x = b.subarray(p, p + n); p += n; }
        else if (tipo === 1) { p += 8; continue; }
        else if (tipo === 5) { p += 4; continue; }
        else break;
        if (!(campo in r)) r[campo] = x;
    }
    return r;
}

// ===== HTML → texto =====
const ENTIDADES = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ', ensp: ' ', emsp: ' ', thinsp: ' ', ndash: '–', mdash: '—', lsquo: '‘', rsquo: '’',
    ldquo: '“', rdquo: '”', bull: '•', hellip: '…', rarr: '→', larr: '←', uarr: '↑', darr: '↓', harr: '↔', rArr: '⇒', lArr: '⇐', hArr: '⇔', ne: '≠', le: '≤', ge: '≥',
    asymp: '≈', infin: '∞', radic: '√', sum: '∑', prod: '∏', minus: '−', forall: '∀', exist: '∃', isin: '∈', notin: '∉', cap: '∩', cup: '∪', sub: '⊂', sup: '⊃', and: '∧', or: '∨',
    euro: '€', trade: '™', alpha: 'α', beta: 'β', gamma: 'γ', delta: 'δ', Delta: 'Δ', lambda: 'λ', mu: 'μ', pi: 'π', sigma: 'σ', Sigma: 'Σ', theta: 'θ', omega: 'ω', Omega: 'Ω',
    zwnj: '', zwj: '', check: '✓', lbrace: '{', rbrace: '}', lbrack: '[', rbrack: ']' };
('iexcl cent pound curren yen brvbar sect uml copy ordf laquo not shy reg macr deg plusmn sup2 sup3 acute micro para middot cedil sup1 ordm raquo frac14 frac12 frac34 iquest ' +
 'Agrave Aacute Acirc Atilde Auml Aring AElig Ccedil Egrave Eacute Ecirc Euml Igrave Iacute Icirc Iuml ETH Ntilde Ograve Oacute Ocirc Otilde Ouml times Oslash Ugrave Uacute Ucirc Uuml Yacute THORN szlig ' +
 'agrave aacute acirc atilde auml aring aelig ccedil egrave eacute ecirc euml igrave iacute icirc iuml eth ntilde ograve oacute ocirc otilde ouml divide oslash ugrave uacute ucirc uuml yacute thorn yuml')
    .split(' ').forEach((n, i) => { ENTIDADES[n] = String.fromCharCode(161 + i); });

function decodificarEntidades(t) {
    return t.replace(/&(?:#(\d{1,7})|#[xX]([0-9a-fA-F]{1,6})|([A-Za-z][A-Za-z0-9]{1,9}));/g, (tudo, dec, hex, nome) => {
        if (nome) return Object.prototype.hasOwnProperty.call(ENTIDADES, nome) ? ENTIDADES[nome] : tudo;
        const c = dec ? parseInt(dec, 10) : parseInt(hex, 16);
        return c === 160 ? ' ' : c < 32 && c !== 10 ? ' ' : c > 0x10ffff || (c >= 0xd800 && c <= 0xdfff) ? '' : String.fromCodePoint(c);
    });
}
const RE_MIDIA_IMG = /<(?:img|svg|canvas|object|embed)\b/i;
const RE_MIDIA_SOM = /\[sound:[^\]]*\]|<(?:audio|video)\b|\[anki:(?:play|tts)/i;

function limparTexto(t) {
    return t.replace(/\r\n?/g, '\n').replace(/[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f\u200b\u2060\ufeff\u00ad]/g, '')
        .replace(/[\ud800-\udbff](?![\udc00-\udfff])|(?<![\ud800-\udbff])[\udc00-\udfff]/g, '')
        .replace(/[ \t\u00a0]+/g, ' ').replace(/ ?\n ?/g, '\n').replace(/\n{3,}/g, '\n\n').trim();
}
function htmlParaTexto(h) {
    let t = h.replace(/<!--[\s\S]*?(?:-->|$)/g, '')
        .replace(/<(script|style|svg|audio|video|object|canvas|iframe|title)\b[\s\S]*?(?:<\/\1\s*>|$)/gi, '')
        .replace(/\[sound:[^\]]*\]/gi, '').replace(/\[anki:tts[^\]]*\][\s\S]*?\[\/anki:tts\]/gi, '').replace(/\[anki:play:[^\]]*\]/gi, '')
        .replace(/\[(\/?)(?:latex|\$\$?)\]/gi, '')
        .replace(/[\r\n]+/g, ' ')
        .replace(/<li\b[^>]*>/gi, '\n• ')
        .replace(/<\/t[dh]\s*>/gi, ' | ').replace(/ \| (\s*<\/tr)/gi, '$1')
        .replace(/<br\b[^>]*>|<\/?(?:div|p|ul|ol|tr|table|h[1-6]|blockquote|pre|hr|section|article|header|footer|dl|dt|dd|details|summary)\b[^>]*>/gi, '\n')
        .replace(/<\/?[a-zA-Z][^>]*>/g, '');
    return limparTexto(decodificarEntidades(t).replace(/\u00a0/g, ' ').replace(/\n(?:[ \t]*\n)+/g, '\n\n'));
}

// ===== Lacunas (cloze) =====
// Devolve o HTML com a lacuna n escondida (ou revelada) e as respostas dela.
function aplicarLacuna(html, n, revelar) {
    const respostas = [];
    let achou = false, desenho = false;
    const ler = (i, dentro) => {
        let s = '';
        while (i < html.length) {
            if (dentro && html.startsWith('}}', i)) return [s, i + 2, true];
            const m = html[i] === '{' && /^\{\{c([\d,]{1,20})::/.exec(html.substr(i, 28));
            if (!m || dentro > 20) { s += html[i++]; continue; }
            const [miolo, fim, fechou] = ler(i + m[0].length, (dentro || 0) + 1);
            if (!fechou) { s += m[0]; i += m[0].length; continue; }
            i = fim;
            const corte = miolo.lastIndexOf('::');
            const texto = corte >= 0 ? miolo.slice(0, corte) : miolo, dica = corte >= 0 ? miolo.slice(corte + 2) : '';
            if (/^\s*image-occlusion:/i.test(miolo)) { desenho = true; continue; }
            if (m[1].split(',').map(Number).indexOf(n) === -1) { s += texto; continue; }
            achou = true; respostas.push(texto);
            s += revelar ? texto : '[' + (htmlParaTexto(dica) ? dica : '...') + ']';
        }
        return [s, i, false];
    };
    return { html: ler(0, 0)[0], achou, desenho, respostas };
}

// ===== Modelos do Anki ({{Campo}}, {{#Campo}}...) =====
function vazioAnki(h) { return !h || !(h.replace(/<\/?(?:br|div|p|span)\b[^>]*>|&nbsp;|\s/gi, '')); }
function montarModelo(modelo, campos, ctx) {
    // blocos condicionais, de dentro para fora
    const re = /\{\{\s*([#^])\s*([^{}]+?)\s*\}\}((?:(?!\{\{\s*[#^])[\s\S])*?)\{\{\s*\/\s*\2\s*\}\}/;
    let t = modelo.replace(/<!--[\s\S]*?-->/g, '');
    for (let i = 0, m; i < 500 && (m = re.exec(t)); i++) {
        const nome = m[2], cl = /^c(\d+)$/.exec(nome);
        const cheio = nome in campos ? !vazioAnki(campos[nome]) : !!cl && Number(cl[1]) === ctx.lacuna;
        t = t.slice(0, m.index) + ((m[1] === '#') === cheio ? m[3] : '') + t.slice(m.index + m[0].length);
    }
    return t.replace(/\{\{([^{}]*)\}\}/g, (tudo, dentro) => {
        const partes = dentro.trim().split(':'), nome = partes.pop().trim(), filtros = partes.map(f => f.trim().toLowerCase());
        if (/^[#^\/]/.test(dentro.trim()) || nome === 'FrontSide') return '';
        if (filtros.some(f => f.startsWith('tts'))) return '';
        const valor = nome in campos ? campos[nome] : '';
        if (filtros.indexOf('cloze') !== -1) {
            const c = aplicarLacuna(valor, ctx.lacuna, ctx.verso);
            if (c.achou) ctx.achouLacuna = true;
            if (c.desenho) ctx.desenho = true;
            ctx.respostas = ctx.respostas.concat(c.respostas);
            return c.html;
        }
        if (filtros.indexOf('type') !== -1 && !ctx.verso) return '';
        if (filtros.indexOf('hint') !== -1 && !ctx.verso) { if (!vazioAnki(valor)) ctx.dicas.push(valor); return ''; }
        return valor;
    });
}

const tamanho = t => { let n = 0; for (const _ of t) n++; return n; };

// Junta frente e verso já em HTML e decide se o card entra. Devolve { f, v, img, som } ou { motivo }
function fecharCard(frenteHtml, versoHtml, extra) {
    const f = htmlParaTexto(frenteHtml);
    let v = htmlParaTexto(versoHtml);
    // muitos modelos repetem a pergunta no verso
    if (f && v !== f && v.startsWith(f) && /^[\s|•:.-]/.test(v.slice(f.length))) v = v.slice(f.length).trim();
    if (extra && extra.respostas && extra.respostas.length) {
        const r = [...new Set(extra.respostas.map(htmlParaTexto).filter(Boolean))].join(' / ');
        if (!r) return { f, motivo: 'imagem' };
        if (r && v !== r) v = r + (v ? '\n\n' + v : '');
    }
    if (extra && extra.dicas && extra.dicas.length) v += '\n\nDica: ' + extra.dicas.map(htmlParaTexto).join(' ');
    const tudo = frenteHtml + versoHtml, img = RE_MIDIA_IMG.test(tudo), som = RE_MIDIA_SOM.test(tudo);
    if (!f || !v) return { f: f || v, motivo: img ? 'imagem' : som ? 'audio' : !f ? 'sem_frente' : 'sem_verso' };
    if (tamanho(f) > MAX_FRENTE) return { f, motivo: 'frente_longa' };
    if (tamanho(v) > MAX_VERSO) return { f, motivo: 'verso_longo' };
    return { f, v, img, som };
}

// ===== Coleção =====
function lerModelos(bd) {
    const modelos = new Map(), baralhos = new Map();
    if (bd.tem('notetypes')) {
        for (const r of bd.ler('notetypes')) modelos.set(r[0], { cloze: lerProto(r[5])[1] === 1, campos: [], cartoes: [] });
        for (const r of bd.ler('fields')) { const m = modelos.get(r[1]); if (m) m.campos[r[2]] = r[3]; }
        for (const r of bd.ler('templates')) {
            const m = modelos.get(r[1]), c = lerProto(r[6]);
            if (m) m.cartoes[r[2]] = { q: c[1] ? utf8.decode(c[1]) : '', a: c[2] ? utf8.decode(c[2]) : '' };
        }
        for (const r of bd.ler('decks')) baralhos.set(r[0], String(r[2]).split('\x1f'));
    } else {
        const col = bd.ler('col').next().value;
        let ms, ds;
        try { ms = JSON.parse(col[10]); ds = JSON.parse(col[11]); } catch (e) { bd.erro(); }
        Object.keys(ms).forEach(id => {
            const m = { cloze: ms[id].type === 1, campos: [], cartoes: [] };
            (ms[id].flds || []).forEach((c, i) => { m.campos[i] = String(c.name); });
            (ms[id].tmpls || []).forEach((c, i) => { m.cartoes[c.ord === undefined ? i : c.ord] = { q: String(c.qfmt || ''), a: String(c.afmt || '') }; });
            modelos.set(Number(id), m);
        });
        Object.keys(ds).forEach(id => baralhos.set(Number(id), String(ds[id].name).split('::')));
    }
    return { modelos, baralhos };
}

const diaBR = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo', year: 'numeric', month: '2-digit', day: '2-digit' });
function somarDias(iso, n) { const d = new Date(iso + 'T12:00:00Z'); d.setUTCDate(d.getUTCDate() + n); return d.toISOString().slice(0, 10); }

function lerColecao(bytes) {
    const bd = new Banco(bytes), { modelos, baralhos } = lerModelos(bd);
    const criacao = bd.ler('col').next().value[2];                       // dia zero da agenda do Anki
    const diaZero = diaBR.format(new Date(criacao * 1000)), hoje = diaBR.format(new Date());
    const notas = new Map();
    for (const r of bd.ler('notes')) notas.set(r[0], { guid: String(r[2]), mid: r[3], tags: String(r[6] || '').trim(), campos: String(r[7]).split('\x1f') });
    const cards = [], recusados = [];
    let total = 0;
    for (const r of bd.ler('cards')) {
        if (++total > MAX_CARDS) falha('Este arquivo tem mais de ' + MAX_CARDS.toLocaleString('pt-BR') + ' cards. Exporte um baralho por vez.');
        const nota = notas.get(r[2]), modelo = nota && modelos.get(nota.mid), ord = r[4];
        const filtrado = r[16] !== 0, did = filtrado ? r[16] : r[3];      // baralho filtrado: vale o de origem
        const baralho = baralhos.get(did) || ['Sem baralho'];
        const cartao = modelo && modelo.cartoes[modelo.cloze ? 0 : ord];
        if (!cartao) { recusados.push({ b: baralho, f: nota ? htmlParaTexto(nota.campos[0]) : '', motivo: 'danificado' }); continue; }
        const campos = Object.create(null);
        modelo.campos.forEach((nome, i) => { campos[nome] = nota.campos[i] || ''; });
        campos.Tags = nota.tags; campos.Deck = baralho.join('::'); campos.Subdeck = baralho[baralho.length - 1];
        campos.Type = ''; campos.Card = ''; campos.CardFlag = '';
        const ctx = verso => ({ verso, lacuna: modelo.cloze ? ord + 1 : 0, respostas: [], dicas: [], achouLacuna: false, desenho: false });
        const cf = ctx(false), cv = ctx(true);
        const frente = montarModelo(cartao.q, campos, cf), verso = montarModelo(cartao.a, campos, cv);
        let c;
        if (cf.desenho) c = { f: htmlParaTexto(frente), motivo: 'imagem' };
        else if (modelo.cloze && !cf.achouLacuna) c = { f: htmlParaTexto(frente), motivo: 'sem_lacuna' };
        else c = fecharCard(frente, verso, { respostas: modelo.cloze ? cf.respostas : [], dicas: cf.dicas });
        if (c.motivo) { recusados.push({ b: baralho, f: c.f, motivo: c.motivo }); continue; }

        // andamento
        const tipo = r[7], vencimento = filtrado && r[15] ? r[15] : r[9];
        c.b = baralho; c.k = nota.guid + ':' + ord; c.s = r[8] === -1;
        if (tipo === 0 || r[12] <= 0) { c.novo = true; c.o = vencimento; }
        else {
            const prox = vencimento > 1e9 ? diaBR.format(new Date(vencimento * 1000)) : somarDias(diaZero, Math.max(-36500, Math.min(36500, vencimento)));
            c.atrasado = prox < hoje;
            c.p = c.atrasado ? hoje : prox;
            c.i = r[10] > 0 ? Math.min(3650, r[10]) : 1;
            c.r = r[12]; c.a = Math.max(0, r[12] - r[13]);
        }
        cards.push(c);
    }
    return { cards, recusados };
}

async function lerPacote(arquivo) {
    const zip = await indiceDoZip(arquivo);
    const nome = ['collection.anki21b', 'collection.anki21', 'collection.anki2'].find(n => zip.has(n));
    if (!nome) falha('Este arquivo não é um pacote do Anki. No Anki, use Arquivo > Exportar e escolha "Pacote de baralho do Anki (.apkg)".');
    let bytes = await extrairDoZip(arquivo, zip.get(nome));
    if (nome === 'collection.anki21b') bytes = descompactarZstd(bytes);
    const r = lerColecao(bytes);
    return Object.assign(r, { tipo: 'apkg', comAndamento: r.cards.some(c => !c.novo) });
}

// ===== .txt =====
function lerTabela(t, sep) {
    const linhas = [];
    let linha = [], campo = '', aspas = false, i = 0;
    const fechar = () => { linha.push(campo); campo = ''; };
    for (; i < t.length; i++) {
        const c = t[i];
        if (aspas) { if (c !== '"') campo += c; else if (t[i + 1] === '"') { campo += '"'; i++; } else aspas = false; }
        else if (c === '"' && campo === '') aspas = true;
        else if (c === sep) fechar();
        else if (c === '\n') { fechar(); if (linha.some(x => x.trim())) linhas.push(linha); linha = []; }
        else campo += c;
    }
    fechar(); if (linha.some(x => x.trim())) linhas.push(linha);
    return linhas;
}
function resumoTexto(t) { // identificador do card quando o .txt não traz o do Anki (dois hashes de 32 bits)
    let a = 0x811c9dc5, b = 5381;
    for (let i = 0; i < t.length; i++) { const c = t.charCodeAt(i); a = Math.imul(a ^ c, 16777619); b = (Math.imul(b, 33) + c) | 0; }
    return (a >>> 0).toString(36) + (b >>> 0).toString(36) + t.length.toString(36);
}
async function lerTxt(arquivo) {
    if (arquivo.size > MAX_TXT) falha('Este arquivo de texto é grande demais. Exporte um baralho por vez.');
    const bytes = new Uint8Array(await arquivo.arrayBuffer());
    let t = utf8.decode(bytes);
    if (t.indexOf('\ufffd') !== -1) t = new TextDecoder('windows-1252').decode(bytes);
    t = t.replace(/^\ufeff/, '').replace(/\r\n?/g, '\n');
    const cab = {};
    let m;
    while ((m = /^#([a-z ]+):(.*)\n?/i.exec(t))) { cab[m[1].trim().toLowerCase()] = m[2].trim(); t = t.slice(m[0].length); }
    const nomes = { tab: '\t', comma: ',', semicolon: ';', space: ' ', pipe: '|', colon: ':' };
    const primeira = t.split('\n', 1)[0];
    const s = cab.separator ? (nomes[cab.separator.toLowerCase()] || cab.separator[0]) : ['\t', ';', ','].find(x => primeira.indexOf(x) !== -1);
    if (!s) falha('Não achamos frente e verso neste arquivo. No Anki, exporte como "Notas em texto simples (.txt)".');
    const col = n => (parseInt(cab[n + ' column'], 10) || 0) - 1, cGuid = col('guid'), cTipo = col('notetype'), cDeck = col('deck'), cTags = col('tags');
    const ehHtml = cab.html !== 'false', cards = [], recusados = [];
    const esc = x => ehHtml ? x : x.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/\n/g, '<br>');
    for (const l of lerTabela(t, s)) {
        const b = (l[cDeck] || cab.deck || 'Sem baralho').split('::');
        const campos = l.filter((_, i) => i !== cGuid && i !== cTipo && i !== cDeck && i !== cTags).map(esc);
        const frente = campos[0] || '', resto = campos.slice(1).filter(x => !vazioAnki(x)).join('<br>');
        const lacunas = [...new Set([...frente.matchAll(/\{\{c([\d,]{1,20})::/g)].flatMap(x => x[1].split(',').map(Number)))].filter(n => n > 0);
        const guid = cGuid >= 0 && l[cGuid];
        const incluir = (c, ord) => {
            if (cards.length + recusados.length >= MAX_CARDS) falha('Este arquivo tem cards demais. Exporte um baralho por vez.');
            if (c.motivo) return recusados.push({ b, f: c.f, motivo: c.motivo });
            cards.push(Object.assign(c, { b, k: guid ? guid + ':' + ord : 'txt:' + resumoTexto(c.f + '\n' + c.v), novo: true, o: cards.length }));
        };
        if (!lacunas.length) { incluir(fecharCard(frente, resto), 0); continue; }
        lacunas.forEach(n => {
            const q = aplicarLacuna(frente, n, false), a = aplicarLacuna(frente, n, true);
            incluir(q.desenho ? { f: '', motivo: 'imagem' } : fecharCard(q.html, a.html + '<br>' + resto, { respostas: q.respostas }), n - 1);
        });
    }
    return { cards, recusados, tipo: 'txt', comAndamento: false };
}

async function lerArquivoAnki(arquivo) {
    if (!arquivo || !arquivo.size) falha('O arquivo está vazio.');
    const ini = await lerPedaco(arquivo, 0, 4);
    const ehZip = ini[0] === 0x50 && ini[1] === 0x4b;
    if (!ehZip && !/\.(txt|csv|tsv)$/i.test(arquivo.name || '')) falha('Escolha um arquivo .apkg (o recomendado) ou .txt exportado pelo Anki.');
    const r = ehZip ? await lerPacote(arquivo) : await lerTxt(arquivo);
    if (!r.cards.length && !r.recusados.length) falha('Não encontramos nenhum card neste arquivo.');
    return r;
}

self.onmessage = async e => {
    try { self.postMessage(Object.assign({ ok: true }, await lerArquivoAnki(e.data.arquivo))); }
    catch (err) {
        if (!(err instanceof ErroAnki)) console.error(err);
        self.postMessage({ ok: false, mensagem: err instanceof ErroAnki ? err.message : 'Não foi possível ler o arquivo. Exporte de novo pelo Anki e tente outra vez.' });
    }
};
