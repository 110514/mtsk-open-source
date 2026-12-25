import Foundation

struct LANWebResource: Sendable {
    let text: String
    func mime(_ type: String) -> LANHTTP.Response { .init(text, mime: type) }
}

enum LANWebPage {
    static let page = LANWebResource(text: css)
    static let script = LANWebResource(text: js)

    static func html() -> LANHTTP.Response {
        .init("""
        <!doctype html>
        <html lang="zh-Hans">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
          <meta name="referrer" content="no-referrer">
          <title>红笺墨语 · 局域网阅读</title>
          <link rel="stylesheet" href="/reader.css?v=7">
          <script src="/reader.js?v=7" defer></script>
        </head>
        <body>
          <a class="skip" href="#content">跳到正文</a>
          <div id="app"><div class="boot">正在打开红笺墨语…</div></div>
          <div id="live" class="sr-only" role="status" aria-live="polite"></div>
          <noscript><p class="noscript">需要启用 JavaScript 才能阅读共享的书籍。</p></noscript>
        </body>
        </html>
        """, mime: "text/html")
    }

    private static let css = #"""
    :root{--paper:#f8f6f1;--desk:#e9e5dc;--ink:#252c2e;--muted:#66706e;--line:#d8d4c9;--accent:#9c263d;--accent-soft:#f0dce0;--panel:#fffdf9;--reader-size:19px;--reader-line:1.95;--reader-weight:400;--reader-width:min(880px, calc(100vw - 230px));--reader-family:"Songti SC","Noto Serif CJK SC","STSong","SimSun",Georgia,serif;color-scheme:light}
    @media(prefers-color-scheme:dark){:root{color-scheme:dark}}
    *{box-sizing:border-box}html{scroll-behavior:smooth;overflow-y:scroll;scrollbar-gutter:stable}body{margin:0;background:var(--paper);color:var(--ink);font-family:"PingFang SC","Microsoft YaHei",system-ui,sans-serif;line-height:1.6;text-rendering:optimizeLegibility}
    button,input,select{font:inherit;color:inherit}button{cursor:pointer}button:disabled{cursor:default;opacity:.45}[hidden]{display:none!important}
    :focus-visible{outline:2px solid var(--accent);outline-offset:3px;border-radius:2px}
    .sr-only,.skip:not(:focus){position:absolute;width:1px;height:1px;overflow:hidden;clip:rect(0 0 0 0);white-space:nowrap}.skip{position:fixed;left:12px;top:12px;z-index:30;background:var(--ink);color:var(--paper);padding:10px 14px}
    .boot{padding:20vh 24px;text-align:center;color:var(--muted)}.noscript{padding:24px}
    .top{display:flex;align-items:center;gap:14px;min-height:64px;padding:10px max(20px,env(safe-area-inset-left));border-bottom:1px solid var(--line);background:var(--paper);position:sticky;top:0;z-index:10}
    .brand{display:flex;align-items:center;gap:10px;margin-right:auto;min-width:0}.brand .wordmark{line-height:1.15}.seal{display:inline-block;width:30px;height:30px;border-radius:24%;overflow:hidden;flex:none;color:transparent;font-size:0;line-height:0;background:#f5413d url(data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAALQAAAC0CAMAAAAKE/YAAAAABGdBTUEAALGPC/xhBQAAACBjSFJNAAB6JgAAgIQAAPoAAACA6AAAdTAAAOpgAAA6mAAAF3CculE8AAAA5FBMVEXpLCfoKybpKybsSkT3sKf84dX95tn3sKboLCfsTkf96Nz/9+r4vLL4vbPpLyr+8OP+7uL4t63/9unrSEL84tfrQz31o5r71cn728/83NH+9unoKiXqODL+9ejqOTTsSUPuYVrsS0X1m5H1o5n1mpH72M3708j95trrRT/+8OTuXVftV1HwdW3vbWbzkYnyiID2raTpLSj1pZz5xbrpMi3pMCv4vrTqOzb959v849fuXlfwdW7+9OftWFLpLSftWVLpNC/3s6nxeHD95dr4u7LpLyn1pJv71Mj6yr/yhn7pMSz///8BAvnsAAAAAWJLR0RLaQuFUAAAAWVJREFUeNrt28dSwzAUQFEFU0wPIjQTAwECDpCEGnrv/P8H4SQwNC/wWCPrwT279xaeu5K0sVIAAAAAAAAAAAAAnFMw+K0eS81eb1+/KQO+nebBoWFzRuxE+6MGm21Fj41LjC4KjFYTWmD0ZMlgta1oNTU9M5vVXGA5Or5d5rMqh9ajs1sg+h9GLy4lqDgevZx0rK04Hr1KNNFE551MNNFEE0000UQTTTTRRBNNNNFEE0000UQTTTTRRBNNNNFEE0000UQTTXRHdU2Li173opK06NqGUptFWdHBVrulHkqKDhqdwW8GcqL19s7buKulROu9/ffxoKVlROvq4cdcbh98AqKPvM+L6FhCdO3k6yY++JyPDk+/r+pnzkc3fkT4Tdejzy8SlpeOR/8a0bZc1brR15KiVav7SrnJuyOVym18V+q7+7w70okeHp+eX/KuSK1g8q9oAAAAAAAAAAAAAAAAAMAf8wosQ6Bn01mltwAAAABJRU5ErkJggg==) center/cover no-repeat;box-shadow:0 1px 3px rgba(0,0,0,.12)}.wordmark{font:700 21px/1.2 var(--reader-family);letter-spacing:.08em}.top small{color:var(--muted);font-size:12px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
    .btn{border:1px solid transparent;border-radius:4px;padding:8px 14px;min-height:38px;background:var(--ink);color:var(--paper);font-weight:600;font-size:14px}.btn:hover{opacity:.88}.btn.quiet{background:transparent;color:var(--ink);border-color:var(--line)}.btn.quiet:hover{border-color:var(--ink)}.library-theme-btn,.top-icon-btn{width:40px;height:40px;display:inline-grid;place-items:center;padding:0;border:0;border-radius:8px;background:transparent;color:var(--ink);flex:none;transition:color .15s,background .15s}.library-theme-btn:hover,.top-icon-btn:hover{color:var(--accent);background:var(--accent-soft)}.library-theme-btn[aria-checked=true]{background:transparent;color:var(--ink)}.library-theme-btn svg,.top-icon-btn svg{width:20px;height:20px;display:block}.btn.link{background:none;color:var(--accent);padding:6px 4px;min-height:36px;border:0;font-weight:500}.btn:active{transform:translateY(1px)}
    .landing{max-width:980px;margin:0 auto;padding:clamp(32px,8vh,96px) 24px 64px;display:grid;grid-template-columns:minmax(0,1.15fr) minmax(260px,.85fr);gap:clamp(32px,7vw,92px);align-items:start}
    .eyebrow{font-size:13px;letter-spacing:.14em;color:var(--accent);margin:0 0 16px}.display{font:700 clamp(38px,6vw,68px)/1.25 var(--reader-family);letter-spacing:-.025em;margin:0}.lede{font-size:17px;color:var(--muted);max-width:28em;margin:22px 0 30px}
    .connect-box{border-left:3px solid var(--accent);padding:6px 0 6px 24px;margin-top:12px}.connect-box h2{font:600 23px/1.45 var(--reader-family);margin:0 0 8px}.connect-box p{margin:0 0 18px;color:var(--muted);font-size:14px}.search{border:1px solid var(--line);background:var(--panel);border-radius:3px;padding:8px 10px;min-width:0;flex:1}
    .note{font-size:12px;color:var(--muted);border-top:1px solid var(--line);padding-top:16px;margin-top:24px;max-width:32em}.shelf-art{display:grid;gap:0;border-top:2px solid var(--ink);padding-top:18px}.art-row{display:grid;grid-template-columns:42px 1fr auto;gap:14px;align-items:baseline;padding:15px 0;border-bottom:1px solid var(--line)}.art-row b{font:600 19px/1.4 var(--reader-family)}.art-row span{font-size:12px;color:var(--muted)}.art-row em{font:400 15px/1.4 var(--reader-family);color:var(--accent);font-style:normal}
    .shelf{max-width:1060px;margin:0 auto;padding:36px 24px 96px}.shelf-intro{display:flex;justify-content:space-between;gap:24px;align-items:end;margin-bottom:26px}.shelf-intro h1{font:700 clamp(30px,4vw,46px)/1.2 var(--reader-family);margin:0}.shelf-intro p{margin:8px 0 0;color:var(--muted);font-size:14px}.shelf-tools{display:flex;gap:12px;align-items:center;margin-bottom:10px}.search{max-width:340px;flex:1}.count{font-size:12px;color:var(--muted);white-space:nowrap}
    .shelf-tabs{display:flex;gap:8px;flex-wrap:wrap;margin:2px 0 18px}.shelf-tab{border:1px solid var(--line);background:transparent;color:var(--muted);border-radius:999px;padding:6px 14px;font-size:13px;min-height:34px;white-space:nowrap;max-width:220px;overflow:hidden;text-overflow:ellipsis}.shelf-tab:hover{border-color:var(--ink);color:var(--ink)}.shelf-tab[aria-pressed=true]{background:var(--accent-soft);border-color:var(--accent);color:var(--accent);font-weight:600}.shelf-empty{padding:44px 0;border-top:2px solid var(--ink);border-bottom:1px solid var(--line);color:var(--muted);font-size:14px;line-height:1.7}.shelf-empty strong{display:block;color:var(--ink);font:600 22px/1.5 var(--reader-family);margin-bottom:5px}
    .cover-grid{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));column-gap:28px;row-gap:34px;margin:12px 0 20px}.cover-card{display:grid;grid-template-columns:88px minmax(0,1fr);gap:15px;align-items:start;text-align:left;border:0;background:transparent;padding:0;min-width:0}.cover-box{position:relative;width:88px;aspect-ratio:.72;border-radius:3px;overflow:hidden;background:var(--accent-soft);box-shadow:0 5px 14px rgba(0,0,0,.16);display:grid;place-items:center}.cover-box img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover;display:block}.cover-fallback{font:600 28px/1 var(--reader-family);color:var(--accent)}.cover-info{min-width:0;padding-top:2px}.cover-title{display:-webkit-box;font:600 18px/1.35 var(--reader-family);color:var(--ink);overflow:hidden;-webkit-line-clamp:2;-webkit-box-orient:vertical;transition:color .15s}.cover-card:hover .cover-title{color:var(--accent)}.cover-meta{display:block;font-size:12px;color:var(--muted);margin-top:5px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.cover-line{display:block;font-size:12px;color:var(--muted);margin-top:8px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.cover-line+.cover-line{margin-top:5px}
    .continue{display:grid;grid-template-columns:minmax(0,1fr) auto;align-items:center;gap:20px;padding:22px 0 26px;border-top:2px solid var(--ink);border-bottom:1px solid var(--line);margin-bottom:10px}.continue .label{font-size:12px;letter-spacing:.12em;color:var(--accent);margin-bottom:8px}.continue h2{font:600 25px/1.35 var(--reader-family);margin:0}.continue p{margin:6px 0 0;font-size:14px;color:var(--muted)}
    .book{display:grid;grid-template-columns:52px minmax(0,1fr) minmax(80px,150px);gap:18px;align-items:center;width:100%;padding:20px 0;border:0;border-bottom:1px solid var(--line);background:transparent;text-align:left}.book:hover .book-title{color:var(--accent)}.book:focus-visible{border-radius:2px}
    .spine{width:52px;height:72px;display:grid;place-items:center;border-left:4px solid var(--accent);background:var(--accent-soft);color:var(--accent);font:700 23px/1 var(--reader-family);box-shadow:inset -3px 0 0 rgba(0,0,0,.05)}.book-title{display:block;font:600 20px/1.4 var(--reader-family);transition:color .15s}.book-by{display:block;font-size:13px;color:var(--muted);margin-top:4px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.book-last{display:block;font-size:13px;color:var(--muted);margin-top:8px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.book-side{text-align:right}.pct{font:600 19px/1.2 var(--reader-family);font-variant-numeric:tabular-nums}.bar{height:3px;background:var(--line);margin-top:10px;overflow:hidden}.bar i{display:block;height:100%;background:var(--accent);width:var(--p,0%)}.tag{font-size:11px;color:var(--muted);display:block;margin-top:7px}
    .empty{padding:54px 0;border-top:2px solid var(--ink);border-bottom:1px solid var(--line);color:var(--muted)}.empty strong{display:block;color:var(--ink);font:600 23px/1.5 var(--reader-family);margin-bottom:6px}
    .reader-page{background:var(--desk);min-height:100vh;padding-bottom:78px}
    .mobile-reader-bar{display:none}.reader-head{display:none;align-items:center;justify-content:space-between;gap:8px;padding:8px max(12px,env(safe-area-inset-left));min-height:44px;background:var(--paper);border-bottom:1px solid var(--line);position:sticky;top:0;z-index:12}.reader-actions{display:flex;align-items:center;gap:4px;padding:3px 8px 5px;border-top:1px solid var(--line);background:var(--paper)}.reader-actions .nav-btn{flex:1;text-align:center;padding:9px 6px;min-height:40px;font-size:14px;color:var(--ink);border-radius:6px}.nav-btn{border:0;background:transparent;padding:8px;min-height:38px;border-radius:4px;font-size:13px;white-space:nowrap}.nav-btn:hover{background:var(--accent-soft);color:var(--accent)}
    .reader-paper{width:var(--reader-width);max-width:calc(100vw - 230px);margin:16px auto 0;padding:clamp(34px,4vw,56px) clamp(28px,5vw,72px) 46px;background:var(--paper);border:1px solid color-mix(in srgb,var(--line) 65%,transparent);box-shadow:0 8px 28px rgba(37,35,28,.045);border-radius:2px}
    .chapter{width:100%;max-width:none;margin:0;padding:0}.chapter h1{font:600 clamp(28px,3vw,36px)/1.45 var(--reader-family);letter-spacing:.012em;margin:0 0 14px;text-align:left;overflow-wrap:anywhere}
    .chapter-meta{display:flex;flex-wrap:wrap;gap:6px 14px;font-size:13px;color:var(--muted);margin:0 0 34px;line-height:1.7}.chapter-meta span+span::before{content:"·";margin-right:14px;color:var(--line)}
    #paragraphs p{font-family:var(--reader-family);font-size:var(--reader-size);font-weight:var(--reader-weight,400);line-height:var(--reader-line);margin:0 0 .82em;padding:0;text-indent:0;white-space:pre-wrap;overflow-wrap:anywhere;word-break:normal;text-align:justify;letter-spacing:.012em}#paragraphs p:last-child{margin-bottom:0}::selection{background:var(--accent-soft);color:var(--ink)}
    .reader-foot{padding:30px 0 0;margin:34px 0 0;border-top:1px solid var(--line);display:flex;justify-content:space-between;gap:16px}.reader-foot .btn{flex:1;padding:9px 14px}
    .side-rail{position:fixed;left:calc(50% + 450px);top:auto;bottom:max(16px,env(safe-area-inset-bottom));transform:none;z-index:14;display:flex;flex-direction:column;gap:6px}.rail-btn{width:60px;min-height:64px;padding:8px 4px 6px;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:4px;border:1px solid var(--line);border-radius:10px;background:var(--paper);color:var(--muted);box-shadow:0 3px 10px rgba(37,35,28,.04);transition:color .14s,border-color .14s,transform .14s}.rail-btn:hover{color:var(--accent);border-color:var(--accent);transform:translateX(-2px)}.rail-btn:active{transform:translateX(-2px) translateY(1px)}.rail-btn:focus-visible{outline-offset:-2px}.rail-btn svg{width:22px;height:22px;display:block}.rail-label{font-size:12px;line-height:1.2;white-space:nowrap}.reader-back-btn{position:fixed;left:calc(50% - 510px);top:16px;z-index:16}
    .syncbar{position:fixed;left:50%;bottom:14px;transform:translateX(-50%);z-index:15;background:var(--paper);border:1px solid var(--line);border-radius:999px;min-height:34px;padding:5px 16px;display:flex;gap:14px;align-items:center;font-size:12px;color:var(--muted);box-shadow:0 5px 18px rgba(37,35,28,.09);max-width:calc(100vw - 32px);white-space:nowrap}.sync-state{display:flex;align-items:center;gap:7px}.dot{width:7px;height:7px;border-radius:50%;background:#668577}.dot.dirty{background:#b9852c}.dot.offline{background:var(--accent)}.reconnect{border:0;background:transparent;color:var(--accent);font:600 12px/1.5 inherit;padding:2px;text-decoration:underline;text-underline-offset:3px}.progress-track{position:fixed;top:0;left:0;height:2px;background:var(--accent);z-index:20;transition:width .12s linear;pointer-events:none}
    .overlay{position:fixed;inset:0;z-index:25;background:rgba(15,24,26,.48);display:flex;justify-content:flex-end}.sheet{background:var(--panel);width:min(440px,100%);height:100%;overflow:auto;padding:24px;box-shadow:-18px 0 50px rgba(0,0,0,.18)}.sheet.center{margin:auto;width:min(510px,calc(100% - 32px));height:auto;max-height:88vh;border-radius:6px;box-shadow:0 24px 70px rgba(0,0,0,.25)}.sheet h2{font:600 24px/1.35 var(--reader-family);margin:0 0 18px;display:flex;justify-content:space-between;align-items:center;gap:12px}.close{border:0;background:none;font-size:22px;min-width:40px;min-height:40px;border-radius:50%}.close:hover{background:var(--accent-soft)}
    .choices{display:flex;flex-wrap:wrap;gap:8px}.choice{border:1px solid var(--line);background:transparent;padding:7px 13px;border-radius:3px;min-height:36px;font-size:13px}.choice[aria-pressed=true]{border-color:var(--accent);color:var(--accent);background:var(--accent-soft)}.catalog-row{display:flex;width:100%;border:0;background:transparent;text-align:left;padding:13px 6px;border-bottom:1px solid var(--line);font:400 16px/1.5 var(--reader-family);gap:12px}.catalog-row:hover{background:var(--accent-soft)}.catalog-row[aria-current=true]{color:var(--accent);font-weight:700}.relay{background:var(--paper);border:1px solid var(--line);padding:16px;margin-top:18px;border-radius:3px}.relay p{font-size:13px;color:var(--muted);margin:0 0 12px}
    .overlay.settings-overlay{align-items:center;justify-content:center;padding:16px}.settings-card{background:var(--panel);color:var(--ink);width:min(580px,calc(100vw - 32px));max-height:calc(100dvh - 32px);overflow:auto;border-radius:14px;padding:20px 28px 20px;box-shadow:0 26px 80px rgba(0,0,0,.28)}.settings-head{display:flex;align-items:center;justify-content:space-between;margin-bottom:4px}.settings-head h2{font:600 22px/1.3 var(--reader-family);margin:0;color:var(--ink)}.settings-card .close{background:var(--line);color:var(--muted);font-size:20px;line-height:1;width:34px;height:34px;min-width:34px;min-height:34px}.settings-card .close:hover{background:var(--accent-soft);color:var(--accent)}
    .pref-row{display:grid;grid-template-columns:84px minmax(0,1fr);align-items:center;gap:12px;padding:6px 0;min-height:46px}.pref-label{font-size:13px;color:var(--muted);line-height:1.4}.pref-control{display:flex;align-items:center;flex-wrap:wrap;gap:8px;min-width:0}.pref-hint{font-size:12px;line-height:1.45;color:var(--muted)}.swatches{display:flex;gap:10px;flex-wrap:wrap}.swatch{width:38px;height:38px;border-radius:50%;border:2px solid transparent;outline:1px solid var(--line);outline-offset:-3px;display:grid;place-items:center;padding:0;background:#e9e8e5;color:var(--accent);box-shadow:inset 0 0 0 1px rgba(0,0,0,.05)}.swatch-stone{background:#e8e8e6}.swatch-paper{background:#faf8f3}.swatch-warm{background:#f3e9cf}.swatch-green{background:#e1efda}.swatch-blue{background:#e0edf5}.swatch-night{background:#1b2428;color:#e0bf70}.swatch[aria-pressed=true]{outline:2px solid var(--accent);outline-offset:1px;border-color:var(--panel)}.swatch svg{width:18px;height:18px;fill:none;stroke:currentColor;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round}
    .pref-control .choices{gap:8px}.pref-control .choice{min-width:74px;border-color:transparent;border-radius:6px;padding:7px 12px;font-size:13px;background:color-mix(in srgb,var(--line) 34%,var(--paper));color:var(--ink)}.pref-control .choice:hover{border-color:var(--line)}.pref-control .choice[aria-pressed=true]{border-color:var(--accent);color:var(--accent);background:var(--accent-soft);font-weight:600}
    .pref-control .choice.weight-choice{min-width:38px;width:38px;padding:6px 0;font-size:15px;line-height:1.3}.stepper{display:inline-grid;grid-template-columns:46px 58px 46px;align-items:center;border:1px solid var(--line);border-radius:7px;background:color-mix(in srgb,var(--line) 30%,var(--paper));overflow:hidden;text-align:center}.stepper button{border:0;background:transparent;min-height:34px;font:600 17px/1 system-ui;color:var(--ink)}.stepper button:hover{color:var(--accent);background:var(--accent-soft)}.stepper output{font-size:14px;color:var(--muted);font-variant-numeric:tabular-nums;border-left:1px solid var(--line);border-right:1px solid var(--line);line-height:34px}
    .switch{width:52px;height:29px;border-radius:999px;border:0;background:#b9bbb7;position:relative;padding:0;transition:background .16s;flex:none}.switch span{position:absolute;left:3px;top:3px;width:23px;height:23px;border-radius:50%;background:#fff;box-shadow:0 1px 4px rgba(0,0,0,.18);transition:left .16s}.switch[aria-checked=true]{background:var(--accent)}.switch[aria-checked=true] span{left:26px}.settings-card .relay{background:transparent;border:0;border-top:1px solid var(--line);border-radius:0;padding:11px 0 0;margin-top:5px}.settings-card .relay p{font-size:12px;color:var(--muted);margin:0;line-height:1.45}.settings-card .relay .pref-control{flex-direction:column;align-items:flex-start;gap:4px;width:100%}.settings-card .relay .choices{gap:6px;width:100%}.settings-card .relay .choice{min-width:0;padding:5px 10px;min-height:30px;font-size:12px}
    [data-theme=stone]{--paper:#ececea;--desk:#dfe0de;--ink:#26292b;--muted:#646c6d;--line:#d1d4d1;--accent:#9c263d;--accent-soft:#eadfe1;--panel:#f8f8f6}
    [data-theme=warm]{--paper:#f4ead2;--desk:#e5d8bc;--ink:#322b21;--muted:#74674f;--line:#d8cbb0;--accent:#91402e;--accent-soft:#eedbd1;--panel:#fbf5e6}
    [data-theme=green]{--paper:#e6f0e1;--desk:#d6e2d0;--ink:#243128;--muted:#5e7062;--line:#c8d6c1;--accent:#8e3348;--accent-soft:#e8d6da;--panel:#f3f8ef}
    [data-theme=blue]{--paper:#e4eef5;--desk:#d3e0e9;--ink:#22313a;--muted:#5b6e7a;--line:#c6d6e1;--accent:#923e5b;--accent-soft:#ead8e0;--panel:#f2f8fc}
    [data-theme=night]{--paper:#182226;--desk:#0f171a;--ink:#d8e0dd;--muted:#94a6a5;--line:#2e3d41;--accent:#e08699;--accent-soft:#392b33;--panel:#202d32;color-scheme:dark}
    [data-theme=night] .pref-control .choice{border-color:#4f6670;background:#2c3d44;color:#e2ecea}
    [data-theme=night] .pref-control .choice:hover{border-color:#7d99a3;background:#344952}
    [data-theme=night] .pref-control .choice[aria-pressed=true]{border-color:#e08699;background:#49313c;color:#f3a8b8}
    [data-theme=night] .stepper{border-color:#4f6670;background:#2c3d44}
    [data-theme=night] .stepper button{color:#e2ecea}
    [data-theme=night] .stepper button:hover{background:#49313c;color:#f3a8b8}
    [data-theme=night] .stepper output{border-color:#4f6670;color:#b9cac8}
    [data-theme=night] .swatch{outline-color:#566d76}
    [data-theme=night] .swatch[aria-pressed=true]{outline-color:#f09bb0;border-color:var(--panel)}
    [data-theme=night] .settings-card .close{background:#344850;color:#dce8e6}
    [data-theme=night] .settings-card .close:hover{background:#49313c;color:#f3a8b8}
    .overlay.catalog-overlay{align-items:flex-start;justify-content:center;background:rgba(15,24,26,.16)}.catalog-panel{position:relative;width:min(900px,calc(100vw - 120px));max-height:min(66vh,620px);display:flex;flex-direction:column;background:var(--paper);color:var(--ink);border-radius:0 0 14px 14px;padding:20px 28px 22px;box-shadow:0 20px 46px rgba(15,24,26,.2)}
    .catalog-head{display:flex;align-items:center;gap:16px;padding-bottom:10px;border-bottom:1px solid var(--line);margin-bottom:8px}.catalog-head h2{padding:0 0 5px;margin:0;font:600 20px/1.2 var(--reader-family);color:var(--accent);position:relative}.catalog-head h2::after{content:"";position:absolute;left:0;right:0;bottom:-11px;height:2px;background:var(--accent)}.catalog-head .catalog-count{font-size:12px;color:var(--muted);white-space:nowrap;flex:none}.catalog-head input{margin-left:auto;border:1px solid var(--line);background:var(--paper);color:var(--ink);border-radius:999px;padding:6px 12px;font-size:13px;min-width:0;width:min(210px,34vw);outline:none}.catalog-head input:focus{border-color:var(--accent)}.catalog-head .close{flex:none}
    .catalog-panel .catalog-list{position:relative;display:grid;grid-template-columns:repeat(2,minmax(0,1fr));column-gap:34px;row-gap:8px;grid-auto-rows:max-content;align-content:start;overflow-y:auto;margin:0;padding:4px 6px 4px 0;min-height:0;overscroll-behavior:contain}.catalog-panel .catalog-row{display:flex;align-items:center;border:0;width:100%;min-height:52px;background:transparent;color:var(--ink);text-align:left;padding:14px 10px;border-radius:6px;font:400 15px/1.75 var(--reader-family);overflow:visible;white-space:normal}.catalog-panel .catalog-row span{display:block;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;line-height:1.75;padding-block:1px}.catalog-panel .catalog-row:hover{background:var(--accent-soft);color:var(--accent)}.catalog-panel .catalog-row[aria-current=true]{color:var(--accent);font-weight:600}.catalog-panel .empty{grid-column:1/-1;padding:28px 8px;border:0}

    @media(max-width:680px){.catalog-panel{width:min(340px,calc(100vw - 32px));max-height:68vh;padding:15px 16px 16px;border-radius:0 0 12px 12px}.catalog-head{gap:8px}.catalog-head h2{font-size:18px}.catalog-head input{flex:1;width:auto;max-width:146px;padding:5px 10px;font-size:12px}.catalog-head .close{width:34px;height:34px;min-width:34px;min-height:34px}.catalog-panel .catalog-list{grid-template-columns:1fr}.catalog-panel .catalog-row{padding:13px 8px}}
    @media(max-width:1080px){.side-rail,.reader-back-btn{display:none}.mobile-reader-bar{display:block;position:sticky;top:0;z-index:12;background:var(--paper);border-bottom:1px solid var(--line);transition:transform .18s ease,opacity .18s ease}.mobile-reader-bar.is-hidden{transform:translateY(-115%);opacity:0;pointer-events:none}.reader-head{display:flex;position:static;border-bottom:0;background:transparent;z-index:auto}.reader-paper{width:auto;max-width:none;margin:10px 0 0;padding:28px 22px 36px;border-left:0;border-right:0;box-shadow:none;border-radius:0}.reader-page{background:var(--paper);padding-bottom:32px}.syncbar{display:none}}
    @media(max-width:760px){.settings-card{padding:18px 16px 18px}.pref-row{grid-template-columns:72px minmax(0,1fr);gap:8px}.pref-label{font-size:13px}.pref-control .choice{min-width:64px;padding:6px 10px;font-size:12px}.swatches{gap:8px}.swatch{width:34px;height:34px}}
    .toast{position:fixed;left:50%;bottom:58px;transform:translateX(-50%);z-index:40;background:color-mix(in srgb,var(--ink) 78%,transparent);backdrop-filter:blur(14px);-webkit-backdrop-filter:blur(14px);color:var(--paper);padding:10px 18px;border-radius:12px;font-size:13px;max-width:min(480px,90vw);box-shadow:0 8px 24px rgba(0,0,0,.2);border:1px solid color-mix(in srgb,var(--paper) 18%,transparent)}
    @media(max-width:560px){.top{gap:6px;padding-left:14px;padding-right:12px}.top small{display:none}.library-theme-btn,.top-icon-btn{width:38px;height:38px}}
    @media(min-width:761px) and (max-width:1040px){.cover-grid{grid-template-columns:repeat(2,minmax(0,1fr));column-gap:32px}}
    @media(max-width:760px){.landing{grid-template-columns:1fr;padding-top:40px}.shelf-tabs{flex-wrap:nowrap;overflow-x:auto;padding-bottom:3px;scrollbar-width:none}.cover-grid{grid-template-columns:1fr;row-gap:28px}.cover-card{grid-template-columns:84px minmax(0,1fr);gap:14px}.cover-box{width:84px}.cover-title{font-size:18px}.shelf-art{display:none}.shelf-intro{display:block}.book{grid-template-columns:44px minmax(0,1fr) 66px;gap:13px}.spine{width:44px;height:64px}.book-last{display:none}.reader-paper{padding:24px 19px 32px}.chapter h1{font-size:26px}.chapter-meta{font-size:12px;margin-bottom:26px;gap:4px 10px}.chapter-meta span+span::before{margin-right:10px}.reader-foot .btn{padding-left:8px;padding-right:8px}}
    @media(prefers-reduced-motion:reduce){html{scroll-behavior:auto}*{animation-duration:.01ms!important;transition:none!important}}
    """#

    private static let js = #"""
    (() => {
    'use strict';
    const $app = document.getElementById('app');
    const live = document.getElementById('live');
    const settingsKey = 'lan-reader.settings.v1';
    const defaults = { size: 19, line: 1.95, weight: 400, width: 0, family: 'serif', theme: 'paper', prefetch: true, showProgress: true };
    const themes = [
      { id: 'stone', title: '素灰' }, { id: 'paper', title: '宣纸' }, { id: 'warm', title: '米黄' },
      { id: 'green', title: '护眼绿' }, { id: 'blue', title: '雾蓝' }, { id: 'night', title: '夜读' }
    ];
    const families = [
      { id: 'sans', title: '黑体', value: '"PingFang SC","Microsoft YaHei",system-ui,sans-serif' },
      { id: 'serif', title: '宋体', value: '"Songti SC","Noto Serif CJK SC","STSong","SimSun",Georgia,serif' },
      { id: 'kai', title: '楷体', value: '"Kaiti SC","STKaiti","KaiTi","BiauKai",serif' },
      { id: 'round', title: '圆体', value: '"HYZhengYuan","HYZhengYuanW","汉仪正圆","汉仪正园","汉仪正圆体","汉仪正园体","Yuanti SC","Yuanti TC","YouYuan","幼圆","PingFang SC","Microsoft YaHei",system-ui,sans-serif' }
    ];
    function storedShelf() { try { return localStorage.getItem('lan-reader.shelf') || 'primary'; } catch (_) { return 'primary'; } }
    function storedView() { try { return localStorage.getItem('lan-reader.view') === 'cover' ? 'cover' : 'list'; } catch (_) { return 'list'; } }
    const S = {
      writable: false, books: [], shelves: [{ id: 'primary', name: '默认书架' }], activeShelf: storedShelf(), viewMode: storedView(), current: null, chapter: null,
      settings: loadSettings(), cache: new Map(), cacheChars: 0, cacheLimit: 12 * 1024 * 1024,
      prefetching: new Set(), prefetchQueue: Promise.resolve(), saveTimer: 0, saveInterval: 0, busySave: false,
      offlineDraft: null, batch: null, conflict: null, baseRevision: '', dayTheme: 'paper', showSyncedOnLibrary: false, renderID: 0, suppressScroll: false, ignoreScrollUntil: 0,
      scrollTimer: 0, chapterLoading: false, modal: null
    };
    class ApiError extends Error {
      constructor(status, message, code, network = false) { super(message); this.status = status; this.code = code; this.network = network; }
    }
    function el(tag, attrs = {}, ...children) {
      const node = document.createElement(tag);
      for (const [k, v] of Object.entries(attrs || {})) {
        if (v === false || v == null) continue;
        if (k === 'class') node.className = v;
        else if (k === 'text') node.textContent = v;
        else if (k === 'dataset') Object.assign(node.dataset, v);
        else if (k.startsWith('on') && typeof v === 'function') node.addEventListener(k.slice(2).toLowerCase(), v);
        else if (v === true) node.setAttribute(k, '');
        else node.setAttribute(k, String(v));
      }
      for (const child of children.flat()) {
        if (child == null || child === false) continue;
        node.append(child instanceof Node ? child : document.createTextNode(String(child)));
      }
      return node;
    }
    function announce(text) { live.textContent = ''; setTimeout(() => { live.textContent = text; }, 30); }
    let toastTimer = 0;
    let headManualUntil = 0, headManualY = 0;
    function toast(text) {
      document.querySelectorAll('.toast').forEach(n => n.remove());
      const node = el('div', { class: 'toast', role: 'status', text });
      document.body.append(node); announce(text);
      clearTimeout(toastTimer); toastTimer = setTimeout(() => node.remove(), 3600);
    }
    function loadSettings() {
      try {
        const raw = JSON.parse(localStorage.getItem(settingsKey) || '{}');
        return {
          size: clampNum(raw.size, 15, 32, defaults.size), line: clampNum(raw.line, 1.4, 2.4, defaults.line),
          weight: [400, 500, 600, 700, 800].includes(raw.weight) ? raw.weight : defaults.weight,
          width: [0, 640, 800, 900, 1000].includes(raw.width) ? raw.width : defaults.width,
          family: families.some(f => f.id === raw.family) ? raw.family : defaults.family,
          theme: themes.some(t => t.id === raw.theme) ? raw.theme : defaults.theme,
          prefetch: typeof raw.prefetch === 'boolean' ? raw.prefetch : defaults.prefetch,
          showProgress: typeof raw.showProgress === 'boolean' ? raw.showProgress : defaults.showProgress
        };
      } catch (_) { return { ...defaults }; }
    }
    function clampNum(v, lo, hi, fallback) { return typeof v === 'number' && Number.isFinite(v) ? Math.min(hi, Math.max(lo, v)) : fallback; }
    function applySettings() {
      const root = document.documentElement.style, s = S.settings;
      root.setProperty('--reader-size', s.size + 'px'); root.setProperty('--reader-line', String(s.line)); root.setProperty('--reader-weight', String(s.weight));
      root.setProperty('--reader-width', s.width > 0 ? s.width + 'px' : 'min(880px, calc(100vw - 230px))');
      root.setProperty('--reader-family', (families.find(f => f.id === s.family) || families[0]).value);
      document.documentElement.dataset.theme = s.theme;
      if (s.theme !== 'night') S.dayTheme = s.theme;
      syncNightButton();
      const pct = document.getElementById('chapter-pct'); if (pct) pct.hidden = !s.showProgress;
      try { localStorage.setItem(settingsKey, JSON.stringify(s)); } catch (_) {}
    }
    function svgIcon(name) {
      const ns = 'http://www.w3.org/2000/svg', svg = document.createElementNS(ns, 'svg');
      svg.setAttribute('viewBox', '0 0 24 24'); svg.setAttribute('aria-hidden', 'true');
      svg.setAttribute('fill', 'none'); svg.setAttribute('stroke', 'currentColor');
      svg.setAttribute('stroke-width', '1.7'); svg.setAttribute('stroke-linecap', 'round'); svg.setAttribute('stroke-linejoin', 'round');
      const shapes = {
        list: ['M8 6h12M8 12h12M8 18h12M4 6h.01M4 12h.01M4 18h.01'],
        grid: ['M4 4h6v6H4zM14 4h6v6h-6zM4 14h6v6H4zM14 14h6v6h-6z'],
        book: ['M5 4.5A2.5 2.5 0 0 1 7.5 2H20v17H7.5A2.5 2.5 0 0 0 5 21.5zM5 4.5v17M9 6h7M9 10h5'],
        download: ['M12 3v12m0 0 4-4m-4 4-4-4M4 17v2a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2v-2'],
        moon: ['M20.5 14.1A8.5 8.5 0 0 1 9.9 3.5 8.5 8.5 0 1 0 20.5 14.1z'],
        sun: ['M12 8a4 4 0 1 0 0 8 4 4 0 0 0 0-8zM12 2v2m0 16v2M4.9 4.9l1.4 1.4m11.4 11.4 1.4 1.4M2 12h2m16 0h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4'],
        sliders: ['M4 6h7m4 0h5M4 12h2m4 0h10M4 18h10m4 0h2M13 6h.01M8 12h.01M16 18h.01'],
        up: ['M6 14.5 12 8.5l6 6'], down: ['M6 9.5 12 15.5l6-6'],
        refresh: ['M20 12a8 8 0 1 1-2.34-5.66M20 4v5h-5'],
        check: ['M5 12.5l4.2 4.2L19 7'],
        back: ['M19 12H5m0 0 6-6m-6 6 6 6']
      };
      for (const d of shapes[name] || []) { const path = document.createElementNS(ns, 'path'); path.setAttribute('d', d); svg.append(path); }
      return svg;
    }
    function syncNightButton() {
      const btn = document.getElementById('rail-night'); if (!btn) return;
      const night = S.settings.theme === 'night';
      btn.replaceChildren(svgIcon(night ? 'sun' : 'moon'), el('span', { class: 'rail-label', text: night ? '日间' : '夜间' }));
      btn.title = night ? '切换到日间主题' : '切换到夜间主题';
      btn.setAttribute('aria-label', btn.title);
    }
    function syncLibraryThemeButton() {
      const night = S.settings.theme === 'night';
      for (const id of ['library-theme-toggle', 'mobile-reader-theme']) {
        const btn = document.getElementById(id); if (!btn) continue;
        btn.replaceChildren(svgIcon(night ? 'moon' : 'sun'));
        btn.title = night ? '当前夜间模式，点击切换到日间' : '当前日间模式，点击切换到夜间';
        btn.setAttribute('aria-label', btn.title);
        btn.setAttribute('aria-checked', String(night));
      }
    }
    function syncLibraryViewButton() {
      const btn = document.getElementById('library-view-toggle'); if (!btn) return;
      const cover = S.viewMode === 'cover';
      btn.replaceChildren(svgIcon(cover ? 'list' : 'grid'));
      btn.title = cover ? '当前书封模式，点击切换到列表模式' : '当前列表模式，点击切换到书封模式';
      btn.setAttribute('aria-label', btn.title);
      btn.setAttribute('aria-pressed', String(cover));
    }
    function toggleLibraryView() {
      S.viewMode = S.viewMode === 'cover' ? 'list' : 'cover';
      try { localStorage.setItem('lan-reader.view', S.viewMode); } catch (_) {}
      renderLibrary();
    }
    function toggleDayNight() {
      const s = S.settings;
      s.theme = s.theme === 'night' ? (S.dayTheme || 'paper') : 'night';
      applySettings();
      syncNightButton();
      syncLibraryThemeButton();
      if (S.current && S.chapter) applySettingsToReader();
    }
    function positionSideRail() {
      const paper = document.querySelector('.reader-paper');
      if (!paper) return;
      const rect = paper.getBoundingClientRect(), left = Math.round(rect.right + 10) + 'px';
      for (const node of document.querySelectorAll('.side-rail')) {
        node.style.right = 'auto'; node.style.left = left;
      }
      const back = document.querySelector('.reader-back-btn');
      if (back) {
        back.style.right = 'auto';
        back.style.left = Math.round(rect.left - 10 - (back.offsetWidth || 60)) + 'px';
      }
    }
    function railButton(id, label, iconName, title, action, extraClass = '') {
      return el('button', { class: 'rail-btn' + (extraClass ? ' ' + extraClass : ''), id, type: 'button', title, 'aria-label': title, onClick: action },
        svgIcon(iconName), el('span', { class: 'rail-label', text: label }));
    }
    function readerBackButton() {
      return railButton('reader-back', '返回书架', 'back', '返回书架', () => { returnToLibrary(); }, 'reader-back-btn');
    }
    function readerRail() {
      const nav = el('nav', { class: 'side-rail', 'aria-label': '阅读工具' });
      const add = (...args) => nav.append(railButton(...args));
      add('rail-catalog', '目录', 'list', '打开章节目录', showCatalog);
      add('rail-settings', '设置', 'sliders', '阅读设置', () => showSettings(false));
      add('rail-night', '夜间', 'moon', '切换到夜间主题', toggleDayNight);
      add('rail-top', '顶部', 'up', '平滑滚动到本页顶部', () => smoothScrollTo(0));
      add('rail-bottom', '底部', 'down', '平滑滚动到本页底部', () => smoothScrollTo(Math.max(0, document.documentElement.scrollHeight - window.innerHeight)));
      syncNightButton();
      return nav;
    }
    function readerHeader() {
      const b = S.current.book, c = S.chapter;
      const prev = el('button', { class: 'nav-btn', text: '上一章', disabled: !c || c.index <= 0, onClick: () => goChapter(-1) });
      const next = el('button', { class: 'nav-btn', text: '下一章', disabled: !c || c.index >= c.total - 1, onClick: () => goChapter(1) });
      return el('div', { class: 'mobile-reader-bar' },
        el('header', { class: 'reader-head' },
          el('button', { class: 'nav-btn', text: '书架', onClick: () => { returnToLibrary(); } }),
          el('button', { class: 'library-theme-btn', id: 'mobile-reader-theme', type: 'button', role: 'switch', onClick: toggleDayNight })),
        el('div', { class: 'reader-actions' },
          el('button', { class: 'nav-btn', text: '目录', onClick: showCatalog }),
          prev, next,
          el('button', { class: 'nav-btn', text: '设置', onClick: () => showSettings(false) })));
    }
    function renderReader(restoreOffset) {
      const current = S.current, c = S.chapter; if (!current || !c) return;
      document.title = c.title + ' · ' + current.book.title;
      const paras = el('div', { id: 'paragraphs' });
      const re = /[^\r\n]+/g; let m;
      while ((m = re.exec(c.text)) !== null) {
        const p = el('p', { dataset: { start: String(m.index) } }); p.textContent = m[0]; paras.append(p);
      }
      const title = el('h1', { text: c.title });
      const words = c.text.replace(/\s+/g, '').length;
      const meta = el('div', { class: 'chapter-meta' }, el('span', { text: current.book.title }), el('span', { text: current.book.author || '佚名' }), el('span', { text: '本章 ' + words + ' 字' }), el('span', { text: '第 ' + (c.index + 1) + ' / ' + c.total + ' 章' }));
      const article = el('article', { class: 'chapter', id: 'content' }, title, meta, paras, el('p', { text: '已到本章末尾。', style: 'margin:40px 0 0;text-align:center;color:var(--muted);font-size:12px;border:0;padding:0' }));
      const foot = el('div', { class: 'reader-foot' }, el('button', { class: 'btn quiet', text: '返回书架', onClick: () => { returnToLibrary(); } }), el('button', { class: 'btn', text: '上一章', disabled: c.index <= 0, onClick: () => goChapter(-1) }), el('button', { class: 'btn', text: '下一章', disabled: c.index >= c.total - 1, onClick: () => goChapter(1) }));
      const paper = el('section', { class: 'reader-paper', 'aria-label': '正文' }, article, foot);
      const progress = el('div', { class: 'progress-track', id: 'reading-progress', style: 'width:0%' });
      const status = el('div', { class: 'sync-state', id: 'sync-state' });
      const relayInfo = el('span', { id: 'relay-info', text: '' });
      const reconnect = el('button', { class: 'reconnect', id: 'reconnect-btn', type: 'button', text: '重新连接', hidden: true, onClick: reconnectNow });
      const sync = el('footer', { class: 'syncbar' }, status, relayInfo, reconnect, el('span', { id: 'chapter-pct', hidden: !S.settings.showProgress, text: '0%' }));
      const page = el('main', { class: 'reader-page', dataset: { reader: 'true' } }, readerHeader(), progress, paper, readerBackButton(), readerRail(), sync);
      page.addEventListener('click', e => {
        const touchLayout = window.matchMedia('(pointer: coarse)').matches || window.innerWidth <= 1080;
        if (!touchLayout || S.modal) return;
        if (e.target.closest('button, a, input, select')) return;
        const selection = window.getSelection();
        if (selection && !selection.isCollapsed) return;
        if (e.clientX < window.innerWidth * 0.25 || e.clientX > window.innerWidth * 0.75) return;
        if (e.clientY < window.innerHeight * 0.25 || e.clientY > window.innerHeight * 0.75) return;
        if (window.scrollY <= 12) return;
        const bar = document.querySelector('.mobile-reader-bar');
        if (!bar) return;
        bar.classList.toggle('is-hidden');
        headManualUntil = performance.now() + 500;
        headManualY = window.scrollY;
      });
      $app.replaceChildren(page);
      positionSideRail();
      syncLibraryThemeButton();
      updateSyncUI(); updateOfflineInfo();
      S.suppressScroll = true; headManualUntil = 0;
      const done = () => { setTimeout(() => { restoreAnchor(restoreOffset || 0); S.ignoreScrollUntil = performance.now() + 240; setTimeout(() => { updatePositionFromScroll(false); S.suppressScroll = false; updateMobileHeadVisibility(); }, 60); }, 0); };
      done();
    }
    function updateMobileHeadVisibility() {
      const head = document.querySelector('.mobile-reader-bar'); if (!head) return;
      const mobile = window.innerWidth <= 1080, y = window.scrollY;
      if (headManualUntil) {
        if (performance.now() < headManualUntil && Math.abs(y - headManualY) < 4) return;
        headManualUntil = 0;
      }
      head.classList.toggle('is-hidden', mobile && y > 12);
    }
    function readerLine() {
      let bottom = 0;
      for (const head of document.querySelectorAll('.mobile-reader-bar, .reader-head')) {
        const style = getComputedStyle(head);
        if (style.display === 'none' || style.position !== 'sticky') continue;
        const rect = head.getBoundingClientRect().bottom;
        if (rect > 0 && rect < window.innerHeight) bottom = Math.max(bottom, rect);
      }
      return bottom + Math.min(88, Math.max(26, (window.innerHeight - bottom) * 0.14));
    }
    async function api(path, body = {}, options = {}) {
      const headers = { 'Content-Type': 'application/json' };
      const controller = new AbortController(), timer = setTimeout(() => controller.abort(), options.timeout || 12000);
      let response;
      try { response = await fetch(path, { method: 'POST', headers, body: JSON.stringify(body), signal: controller.signal, cache: 'no-store', credentials: 'omit' }); }
      catch (e) { clearTimeout(timer); throw new ApiError(0, e.name === 'AbortError' ? '连接超时，请重试。' : '连接已断开。', 'network', true); }
      clearTimeout(timer);
      let data = {}; try { data = await response.json(); } catch (_) {}
      if (!response.ok) throw new ApiError(response.status, data.error || '操作没有完成。', data.code || '');
      return data;
    }
    function setModal(content) {
      closeModal(); S.modal = content;
      const overlayClass = content.classList.contains('settings-card') ? 'overlay settings-overlay' : (content.classList.contains('catalog-panel') ? 'overlay catalog-overlay' : 'overlay');
      const overlay = el('div', { class: overlayClass, onClick: e => { if (e.target === overlay) closeModal(); } }, content);
      document.body.append(overlay);
      const focusable = overlay.querySelector('button') || overlay.querySelector('input, select');
      if (focusable) setTimeout(() => focusable.focus(), 30);
    }
    function closeModal(force) {
      if (S.modal && !force && S.modal.dataset.locked === 'true') return;
      document.querySelectorAll('.overlay').forEach(n => n.remove()); S.modal = null;
    }
    function confirmSheet(title, text, actionText, onAction, dismissText = '取消') {
      const sheet = el('section', { class: 'sheet center', role: 'dialog', 'aria-modal': 'true', 'aria-label': title });
      sheet.append(el('h2', {}, title, el('button', { class: 'close', 'aria-label': '关闭', text: '×', onClick: closeModal })),
        el('p', { text, style: 'color:var(--muted);margin:0 0 22px;font-size:14px;line-height:1.75' }),
        el('div', { class: 'choices' }, el('button', { class: 'btn', text: actionText, onClick: async () => { closeModal(); await onAction(); } }),
          dismissText ? el('button', { class: 'btn quiet', text: dismissText, onClick: closeModal }) : null));
      setModal(sheet);
    }
    function brand(sub) {
      return el('div', { class: 'brand' }, el('span', { class: 'seal', 'aria-hidden': 'true', text: '笺' }), el('span', { class: 'wordmark', text: '红笺墨语' }), sub ? el('small', { text: sub }) : null);
    }
    function reconnectAfterUnauthorized() {
      if (S.chapter) { closeModal(true); reconnectNow(); }
      else refreshSession();
    }
    function showConnect(message) {
      S.current = null; S.chapter = null; document.title = '红笺墨语 · 局域网阅读'; closeModal(true);
      const app = el('main', {}, el('div', { class: 'top' }, brand('局域网阅读')),
        el('div', { class: 'landing' },
          el('section', {}, el('p', { class: 'eyebrow', text: '从手机到浏览器' }), el('h1', { class: 'display', text: '把手机上的书，接到这块屏幕上。' }),
            el('p', { class: 'lede', text: '在红笺墨语里打开「局域网阅读」后，同一 Wi‑Fi 下的设备打开地址即可直接进入书架，不需要配对或确认。' }),
            el('div', { class: 'connect-box' }, el('h2', { text: message || '在同一个 Wi‑Fi 下开始阅读' }), el('p', { text: '请先确认手机上的「局域网阅读」已经开启。如果打不开，请检查两台设备是否在同一网络，以及手机显示的地址和端口。' }),
              el('button', { class: 'btn', id: 'request-pair', text: '进入书架', onClick: () => refreshSession() })),
            el('p', { class: 'note', text: '仅在可信的家庭或私人 Wi‑Fi 使用。局域网内任何能打开此地址的设备都可以访问书架并保存进度；连接通过普通 HTTP 传输，未加密。关闭手机上的共享后，此页面的访问会中止。' })),
          el('aside', { class: 'shelf-art', 'aria-label': '书架示意' },
            el('div', { class: 'art-row' }, el('span', { text: '01' }), el('b', { text: '长夜与灯' }), el('em', { text: '第 128 章' })),
            el('div', { class: 'art-row' }, el('span', { text: '02' }), el('b', { text: '山雨记' }), el('em', { text: '第 24 章' })),
            el('div', { class: 'art-row' }, el('span', { text: '03' }), el('b', { text: '旧书店的来信' }), el('em', { text: '第 7 章' })))));
      $app.replaceChildren(app);
    }
    async function refreshSession() {
      try {
        const res = await api('/api/v1/session', {});
        S.books = res.books || []; S.writable = !!res.writable;
        S.shelves = Array.isArray(res.shelves) && res.shelves.length ? res.shelves : [{ id: 'primary', name: '默认书架' }];
        if (!S.shelves.some(item => item.id === S.activeShelf)) S.activeShelf = 'primary';
        if (S.current && S.chapter) { S.current.writable = S.writable; updateSyncUI(); }
        else { S.current = null; renderLibrary(); }
      } catch (e) {
        if (!S.chapter) showConnect(e.network || e.status === 503 ? '暂时无法连接手机，请确认「局域网阅读」已开启并正在运行。' : e.message);
        else toast(e.network || e.status === 503 ? '与手机的连接已中断，请确认共享仍处于开启状态。' : e.message);
      }
    }
    function initCoverStyle(node, index) {
      const tones = ['#9c263d', '#405b72', '#617052', '#875439', '#60537c'];
      const color = tones[Math.abs(index) % tones.length];
      node.style.borderLeftColor = color; node.style.color = color;
      node.style.background = 'color-mix(in srgb, ' + color + ' 10%, var(--paper))';
    }
    function progressPct(book) { return Math.round(clampNum(book.progress, 0, 1, 0) * 100); }
    function renderLibrary() {
      const id = ++S.renderID; closeModal(true);
      if (!S.shelves.some(item => item.id === S.activeShelf)) S.activeShelf = 'primary';
      const activeShelf = S.shelves.find(item => item.id === S.activeShelf) || { id: 'primary', name: '默认书架' };
      S.current = null; S.chapter = null; S.modal = null; document.title = activeShelf.name + ' · 红笺墨语';
      const page = el('main');
      const viewButton = el('button', { class: 'top-icon-btn', id: 'library-view-toggle', type: 'button', onClick: toggleLibraryView });
      const themeButton = el('button', { class: 'library-theme-btn', id: 'library-theme-toggle', type: 'button', role: 'switch', onClick: toggleDayNight });
      const refresh = el('button', { class: 'top-icon-btn', id: 'library-refresh', type: 'button', title: '刷新书架', 'aria-label': '刷新书架', onClick: () => refreshSession() }, svgIcon('refresh'));
      page.append(el('header', { class: 'top' }, brand(''), viewButton, themeButton, refresh));
      const shelf = el('section', { class: 'shelf', id: 'content' });
      const search = el('input', { class: 'search', type: 'search', placeholder: '搜索书名或作者', 'aria-label': '搜索共享的书籍' });
      const count = el('span', { class: 'count' });
      const list = el('div');
      const query = search;
      const shelfBooks = () => S.books.filter(book => (book.shelf || 'primary') === S.activeShelf);
      const filtered = () => { const q = query.value.trim().toLocaleLowerCase(); return shelfBooks().filter(b => !q || (b.title || '').toLocaleLowerCase().includes(q) || (b.author || '').toLocaleLowerCase().includes(q)); };
      const booksNow = shelfBooks();
      shelf.append(el('div', { class: 'shelf-intro' }, el('div', {}, el('h1', { text: activeShelf.name }))));
      if (S.shelves.length > 1) {
        shelf.append(el('nav', { class: 'shelf-tabs', 'aria-label': '切换书架' }, S.shelves.map(item => el('button', {
          class: 'shelf-tab', type: 'button', title: item.name, 'aria-pressed': String(item.id === activeShelf.id), text: item.name,
          onClick: () => { if (S.activeShelf === item.id) return; S.activeShelf = item.id; try { localStorage.setItem('lan-reader.shelf', item.id); } catch (_) {} renderLibrary(); }
        }))));
      }
      if (booksNow.length) {
        const recent = booksNow.slice().sort((a, b) => (b.progress || 0) - (a.progress || 0))[0];
        shelf.append(el('div', { class: 'continue' }, el('div', {}, el('div', { class: 'label', text: '接着上次读' }), el('h2', { text: recent.title }),
          el('p', { text: (recent.author ? recent.author + ' · ' : '') + (recent.chapterTitle || '尚未开始') })), el('button', { class: 'btn', text: '继续阅读', onClick: () => openBook(recent) })),
          el('div', { class: 'shelf-tools' }, search, count));
      }
      const paint = () => {
        list.replaceChildren(); const rows = filtered(); count.textContent = rows.length + ' 本';
        if (!rows.length) {
          if (!booksNow.length) {
            list.append(el('div', { class: 'shelf-empty' }, el('strong', { text: activeShelf.id === 'primary' ? '还没有共享书籍' : '这个书架还没有书' }),
              activeShelf.id === 'primary' ? '请在手机上确认书架中有可共享的书籍，并开启局域网阅读。' : '书籍归类跟随手机端的分组设置，可在手机上将书籍移动到「' + activeShelf.name + '」。'));
          } else list.append(el('div', { class: 'empty' }, el('strong', { text: '没有找到匹配的书' }), '换个书名或作者试试。'));
          return;
        }
        if (S.viewMode === 'cover') {
          const grid = el('div', { class: 'cover-grid' });
          rows.forEach((book, i) => {
            const image = el('img', { src: book.cover || ('/api/v1/cover/' + encodeURIComponent(book.id)), alt: '', loading: 'lazy' });
            image.addEventListener('error', () => image.remove());
            const box = el('span', { class: 'cover-box' }, el('span', { class: 'cover-fallback', 'aria-hidden': 'true', text: (book.title || '书').trim().slice(0, 1) }), image);
            const meta = (book.author || '佚名') + (book.totalChapters ? ' · 共 ' + book.totalChapters + ' 章' : '');
            grid.append(el('button', { class: 'cover-card', type: 'button', title: book.title, onClick: () => openBook(book) }, box,
              el('span', { class: 'cover-info' }, el('span', { class: 'cover-title', text: book.title }), el('span', { class: 'cover-meta', text: meta }),
                el('span', { class: 'cover-line', text: '已读：' + (book.chapterTitle || '尚未开始') }),
                el('span', { class: 'cover-line', text: '最新：' + (book.latestChapterTitle || '—') }))));
          });
          list.append(grid);
        } else {
          rows.forEach((book, i) => {
            const spine = el('span', { class: 'spine', 'aria-hidden': 'true', text: (book.title || '书').trim().slice(0, 1) }); initCoverStyle(spine, i);
            const side = el('span', { class: 'book-side' }, el('span', { class: 'pct', text: progressPct(book) + '%' }),
              el('span', { class: 'bar', 'aria-hidden': 'true' }, el('i', { style: '--p:' + progressPct(book) + '%' })),
              el('span', { class: 'tag', text: book.kind === 'local' ? (book.format === 'epub' ? '本地 EPUB' : '本地 TXT') : '在线书架' }));
            list.append(el('button', { class: 'book', type: 'button', onClick: () => openBook(book) }, spine,
              el('span', {}, el('span', { class: 'book-title', text: book.title }), el('span', { class: 'book-by', text: book.author || '佚名' }),
                el('span', { class: 'book-last', text: book.chapterTitle || '尚未开始' })), side));
          });
        }
      };
      search.addEventListener('input', paint);
      shelf.append(list);
      page.append(shelf); if (id === S.renderID) $app.replaceChildren(page);
      syncLibraryThemeButton();
      syncLibraryViewButton();
      paint();
      if (S.showSyncedOnLibrary) { S.showSyncedOnLibrary = false; setTimeout(() => toast('已同步到手机'), 120); }
      if (S.offlineDraft && S.offlineDraft.bookId) {
        const b = S.books.find(x => x.id === S.offlineDraft.bookId);
        if (b) setTimeout(() => confirmSheet('有一处位置尚未同步', '电脑上还有未保存到手机的位置。现在继续打开那本书，把位置补交给手机吗？', '继续上次阅读', () => openBook(b, true)), 80);
      }
    }
    async function openBook(book, resume = true) {
      try {
        const cat = await api('/api/v1/catalog', { bookId: book.id });
        S.current = { book, cat, writable: !!cat.writable, network: !!cat.network }; S.baseRevision = cat.progressRevision || '';
        S.writable = S.current.writable;
        const r = cat.resume || { index: 0, offset: 0 };
        const savedDraft = S.offlineDraft && S.offlineDraft.bookId === book.id ? S.offlineDraft : null;
        await loadChapter(savedDraft ? savedDraft.index : r.index, savedDraft ? savedDraft.offset : (resume ? r.offset : 0), { fromDraft: !!savedDraft });
      } catch (e) {
        if (e.network) toast('无法连接手机，请确认共享服务仍在前台运行。');
        else if (e.status === 401) showConnect('暂时无法连接手机，请确认共享已开启');
        else toast(e.message);
      }
    }
    function chapterPosition() {
      const ps = [...document.querySelectorAll('#paragraphs p')]; if (!ps.length || !S.chapter) return S.chapter ? S.chapter.position : 0;
      const lineY = readerLine();
      let target = ps.find(p => p.getBoundingClientRect().bottom > lineY + 0.5) || ps[ps.length - 1];
      const node = target.firstChild, start = Number(target.dataset.start || 0);
      if (!node) return start;
      const range = document.createRange(); let lo = 0, hi = node.length;
      while (lo < hi) {
        const mid = (lo + hi) >> 1;
        try { range.setStart(node, mid); range.setEnd(node, Math.min(node.length, mid + 1)); } catch (_) { return start; }
        const rect = range.getBoundingClientRect();
        if (rect.bottom <= lineY + 0.5) lo = mid + 1; else hi = mid;
      }
      return start + Math.min(lo, node.length);
    }
    function smoothScrollTo(y) {
      const reduced = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
      window.scrollTo({ top: Math.max(0, y), left: 0, behavior: reduced ? 'auto' : 'smooth' });
    }
    function jumpTo(y) {
      const root = document.documentElement, prior = root.style.scrollBehavior, top = Math.max(0, y);
      root.style.scrollBehavior = 'auto';
      window.scrollTo({ top, left: 0, behavior: 'instant' });
      root.scrollTop = top;
      root.style.scrollBehavior = prior;
    }
    function restoreAnchor(offset) {
      const ps = [...document.querySelectorAll('#paragraphs p')]; if (!ps.length) return;
      const firstStart = Number(ps[0].dataset.start || 0);
      if (offset <= firstStart) { jumpTo(0); return; }
      let target = ps[0], start = firstStart, local = 0;
      if (offset >= firstStart) {
        const last = ps[ps.length - 1];
        target = last; start = Number(last.dataset.start || 0); local = last.firstChild ? last.firstChild.length : 0;
        for (const p of ps) {
          const s = Number(p.dataset.start || 0), len = p.firstChild ? p.firstChild.length : 0;
          if (offset >= s && offset < s + len) { target = p; start = s; local = offset - s; break; }
          if (offset === s + len) {
            const next = ps[ps.indexOf(p) + 1];
            if (next && (Number(next.dataset.start) === offset + 1 || Number(next.dataset.start) === offset + 2)) { target = next; start = Number(next.dataset.start); local = 0; }
            else { target = p; start = s; local = len; }
            break;
          }
        }
      }
      const node = target.firstChild; if (!node) { jumpTo(0); return; }
      const range = document.createRange(); range.setStart(node, Math.max(0, Math.min(local, node.length))); range.collapse(true);
      const rect = range.getBoundingClientRect();
      if (!rect || (rect.top === 0 && rect.bottom === 0 && rect.height === 0)) { jumpTo(0); return; }
      jumpTo(window.scrollY + rect.top - readerLine());
    }
    function updatePositionFromScroll(markDirty) {
      if (!S.chapter || S.suppressScroll || S.chapterLoading) return;
      const pos = chapterPosition(); const max = S.chapter.text.length;
      const p = Math.min(max, Math.max(0, pos));
      if (p !== S.chapter.position) { S.chapter.position = p; if (markDirty) markDirtyPosition(); }
      const pct = max ? Math.round((p / max) * 100) : 100;
      const bar = document.getElementById('reading-progress'), label = document.getElementById('chapter-pct');
      if (bar) bar.style.width = pct + '%'; if (label) label.textContent = pct + '%';
    }
    function markDirtyPosition() {
      const c = S.chapter; if (!c) return;
      c.dirty = true;
      S.offlineDraft = { bookId: S.current.book.id, index: c.index, offset: c.position, contentRevision: c.revision, baseRevision: c.baseRevision };
      updateSyncUI();
      clearTimeout(S.saveTimer);
      if (S.writable && !c.draftOnly && !c.conflict) S.saveTimer = setTimeout(() => saveNow(), 1800);
    }
    function updateSyncUI() {
      const state = document.getElementById('sync-state'); if (!state) return;
      const c = S.chapter, s = S.offlineDraft && S.offlineDraft.bookId === S.current?.book.id && S.offlineDraft.index === c?.index;
      let cls = 'dot', text = '已同步到手机';
      if (!S.current) return;
      if (!S.current.writable) { cls = 'dot dirty'; text = '仅查看 · 不写回进度'; }
      else if (c && c.saving) { cls = 'dot dirty'; text = '正在保存…'; }
      else if (c && c.offline) { cls = 'dot offline'; text = '已断开 · 位置留在当前页面'; }
      else if ((c && c.dirty) || s) { cls = 'dot dirty'; text = '等待保存到手机'; }
      state.replaceChildren(el('span', { class: cls, 'aria-hidden': 'true' }), document.createTextNode(text));
      const reconnect = document.getElementById('reconnect-btn');
      if (reconnect) reconnect.hidden = !(c && (c.offline || c.dirty) && S.current.writable);
      const bar = state.closest('.syncbar');
      const settled = !!S.current.writable && !(c && (c.saving || c.offline || c.dirty)) && !s;
      if (bar) bar.hidden = settled;
    }
    function updateOfflineInfo() {
      const info = document.getElementById('relay-info'); if (!info || !S.chapter) return;
      const through = offlineThrough();
      info.textContent = through > S.chapter.index ? '离线可读至第 ' + (through + 1) + ' 章' : '';
    }
    function offlineThrough() {
      if (!S.current || !S.chapter) return 0; let i = S.chapter.index, key = k => S.current.book.id + ':' + k;
      while (i < S.current.cat.chapters.length - 1 && (S.cache.has(key(i + 1)) || (S.chapter && S.chapter.index === i + 1))) i++;
      return i;
    }
    function cacheKey(index) { return S.current.book.id + ':' + index; }
    function cachePut(index, payload) {
      const key = cacheKey(index); if (S.cache.has(key)) return true;
      const size = (payload.text || '').length;
      if (S.cache.size >= 80 || S.cacheChars + size > S.cacheLimit) {
        for (const [oldKey, old] of S.cache) {
          if (S.cache.size < 76 && S.cacheChars + size <= S.cacheLimit) break;
          const oldIndex = Number(oldKey.split(':').slice(-1)[0]);
          if (!old.pinned && (!S.chapter || oldIndex !== S.chapter.index)) { S.cache.delete(oldKey); S.cacheChars -= old.size; }
        }
      }
      if (S.cache.size >= 80 || S.cacheChars + size > S.cacheLimit) return false;
      S.cache.set(key, { ...payload, size }); S.cacheChars += size; updateOfflineInfo(); return true;
    }
    async function loadChapter(index, position = 0, options = {}) {
      if (!S.current || S.chapterLoading) return;
      const total = S.current.cat.chapters.length; if (index < 0 || index >= total) return;
      S.chapterLoading = true; clearTimeout(S.saveTimer); closeModal(true);
      try {
        let payload = S.cache.get(cacheKey(index));
        let fromCache = !!payload;
        if (!payload) {
          try { payload = await api('/api/v1/chapter', { bookId: S.current.book.id, index, position: 0 }); cachePut(index, { ...payload, pinned: false }); }
          catch (e) {
            if (e.network) { S.chapterLoading = false; showOffline(index); return; }
            if (e.status === 401) { S.chapterLoading = false; reconnectAfterUnauthorized(); return; }
            throw e;
          }
        }
        if (!S.current) return;
        const forBook = S.offlineDraft && S.offlineDraft.bookId === S.current.book.id ? S.offlineDraft : null;
        const draft = forBook && forBook.index === index ? forBook : null;
        const c = { index, title: payload.title, text: payload.text || '', total: payload.total || total,
          revision: payload.revision, baseRevision: forBook ? forBook.baseRevision : (fromCache ? S.baseRevision : (payload.progressRevision || S.baseRevision)),
          position: draft ? draft.offset : position, dirty: !!draft, saving: false, offline: !!forBook, conflict: false,
          draftOnly: !S.writable };
        if (!fromCache && payload.progressRevision && !forBook) S.baseRevision = payload.progressRevision;
        S.chapter = c; S.chapterLoading = false;
        renderReader(c.position);
        if (draft) { S.offlineDraft = { ...draft, contentRevision: c.revision }; if (S.writable) setTimeout(() => saveNow(), 200); }
        startAutoSave();
        prefetchAround(index);
      } catch (e) {
        S.chapterLoading = false;
        if (e.status === 409 && e.code === 'uncached') toast(e.message);
        else if (e.status === 401) showConnect('暂时无法连接手机，请确认共享已开启');
        else toast(e.message);
      }
    }
    function startAutoSave() {
      if (S.saveInterval) return;
      S.saveInterval = setInterval(() => { if (S.chapter && S.chapter.dirty && S.writable && !S.busySave && !S.chapter.conflict) saveNow(); }, 10000);
    }
    function stopAutoSave() { clearInterval(S.saveInterval); S.saveInterval = 0; clearTimeout(S.saveTimer); }
    async function returnToLibrary() {
      if (!S.chapter) { renderLibrary(); return; }
      await flushBeforeLeave();
      S.showSyncedOnLibrary = !!S.writable && !S.chapter.offline && !S.chapter.dirty && !S.chapter.conflict;
      renderLibrary();
    }
    async function flushBeforeLeave() {
      if (!S.chapter) return;
      updatePositionFromScroll(true);
      if (S.chapter.dirty && S.writable) await saveNow(true);
      stopAutoSave();
    }
    async function saveNow(silent = false) {
      const c = S.chapter, cur = S.current; if (!c || !cur || S.busySave || !cur.writable || !S.writable) { updateSyncUI(); return false; }
      if (c.conflict) return false;
      if (!c.dirty && !silent) return true;
      const snapshot = { index: c.index, offset: c.position, contentRevision: c.revision, baseRevision: c.baseRevision };
      S.busySave = true; c.saving = true; updateSyncUI();
      try {
        const res = await api('/api/v1/progress', { bookId: cur.book.id, ...snapshot, requestId: cryptoRandom() });
        c.baseRevision = res.revision; S.baseRevision = res.revision; S.busySave = false; c.saving = false;
        // More scrolling may have happened while the request was in flight.
        if (c.index === snapshot.index && c.revision === snapshot.contentRevision) {
          c.offline = false; c.dirty = Math.abs(c.position - snapshot.offset) > 0;
          if (S.offlineDraft && S.offlineDraft.bookId === cur.book.id && S.offlineDraft.index === c.index) {
            if (c.dirty) S.offlineDraft = { bookId: cur.book.id, index: c.index, offset: c.position, contentRevision: c.revision, baseRevision: c.baseRevision };
            else S.offlineDraft = null;
          }
          const book = S.books.find(b => b.id === cur.book.id); if (book) { book.chapterTitle = c.title; book.progress = c.total > 1 ? (c.index + c.position / Math.max(1, c.text.length)) / c.total : c.position / Math.max(1, c.text.length); }
        }
        updateSyncUI(); updateOfflineInfo();
        if (!silent) announce('已同步到手机');
        if (c.dirty && c.index === snapshot.index && !c.conflict) { clearTimeout(S.saveTimer); S.saveTimer = setTimeout(() => saveNow(), 1800); }
        return true;
      } catch (e) {
        S.busySave = false; c.saving = false;
        if (c.index === snapshot.index) {
          if (e.network) { c.offline = true; updateSyncUI(); }
          else if (e.status === 401) { updateSyncUI(); reconnectAfterUnauthorized(); }
          else if (e.status === 403) { c.draftOnly = true; S.writable = false; cur.writable = false; toast(e.message); updateSyncUI(); }
          else if (e.status === 409 && e.code === 'conflict') { c.conflict = true; c.offline = false; updateSyncUI(); await openConflict(); }
          else toast(e.message);
        }
        return false;
      } finally { S.busySave = false; }
    }
    function cryptoRandom() { const b = new Uint8Array(16); crypto.getRandomValues(b); return [...b].map(x => x.toString(16).padStart(2, '0')).join(''); }
    async function refreshCatalog() {
      const cat = await api('/api/v1/catalog', { bookId: S.current.book.id });
      S.current.cat = Object.assign({}, S.current.cat, cat);
      S.current.writable = !!cat.writable; S.writable = S.current.writable;
      return cat;
    }
    async function reconnectNow() {
      if (!S.chapter) return;
      try {
        await refreshCatalog();
        S.chapter.conflict = false; S.chapter.offline = false;
        const saved = await saveNow(true);
        if (saved) toast('已重新连接，位置已保存到手机');
      } catch (e) {
        toast(e.network || e.status === 503 ? '仍无法连接手机。请确认「局域网阅读」已重新开始共享。' : e.message);
      }
    }
    async function handleReconnected() {
      if (!S.chapter || !S.current) return;
      const draft = S.offlineDraft;
      if (!draft) { toast('已重新连接'); return; }
      try { await refreshCatalog(); }
      catch (e) { toast(e.message); return; }
      if (S.chapter) S.chapter.conflict = false;
      await saveNow(true);
    }
    async function openConflict() {
      if (S.conflict) return; S.conflict = { open: true };
      let resume = { index: S.chapter.index, offset: S.chapter.position };
      try { const cat = await refreshCatalog(); resume = cat.resume || resume; S.baseRevision = cat.progressRevision || S.baseRevision; } catch (e) { if (e.status === 401) { reconnectAfterUnauthorized(); return; } }
      const clientChapter = S.chapter.title, phoneChapter = S.current.cat.chapters[resume.index] || '第 ' + (resume.index + 1) + ' 章';
      const phonePct = Math.round(((resume.index + (resume.fraction || 0)) / Math.max(1, S.current.cat.chapters.length)) * 100);
      const clientPct = Math.round(((S.chapter.index + S.chapter.position / Math.max(1, S.chapter.text.length)) / Math.max(1, S.current.cat.chapters.length)) * 100);
      const panel = el('section', { class: 'sheet center', role: 'dialog', 'aria-modal': 'true', 'aria-label': '阅读位置冲突' });
      panel.dataset.locked = 'true';
      panel.append(el('h2', { text: '两端读到了不同位置' }),
        el('p', { text: '手机上的进度在你离线期间发生了变化。选择一端继续，另一端的位置不会被悄悄覆盖。', style: 'color:var(--muted);font-size:14px;line-height:1.75;margin:0 0 18px' }),
        el('div', { class: 'relay' }, el('strong', { text: '手机 · ' + phonePct + '%' }), el('p', { text: '第 ' + (resume.index + 1) + ' 章 · ' + phoneChapter, style: 'margin:6px 0 0' })),
        el('div', { class: 'relay' }, el('strong', { text: '这台电脑 · ' + clientPct + '%' }), el('p', { text: '第 ' + (S.chapter.index + 1) + ' 章 · ' + clientChapter, style: 'margin:6px 0 0' })),
        el('div', { class: 'choices', style: 'margin-top:20px' },
          el('button', { class: 'btn', text: '用手机的位置', onClick: async () => { S.conflict = null; S.offlineDraft = null; closeModal(true); S.chapter.dirty = false; stopAutoSave(); S.chapter = null; await loadChapter(resume.index, resume.offset, { fromDraft: true }); } }),
          el('button', { class: 'btn quiet', text: '保留电脑的位置', onClick: () => keepComputerPosition(panel) })));
      setModal(panel);
    }
    async function keepComputerPosition(panel) {
      const button = panel.querySelectorAll('button')[1], old = button.textContent;
      button.textContent = '正在确认…'; button.disabled = true;
      try {
        const base = await probeServerBaseline(S.current.book.id, S.chapter);
        if (!base) throw new ApiError(409, '手机上的正文已更新，请改用手机位置或重新打开这一章。', 'conflict');
        S.chapter.baseRevision = base; S.baseRevision = base; S.chapter.conflict = false; S.chapter.dirty = true;
        S.offlineDraft = { bookId: S.current.book.id, index: S.chapter.index, offset: S.chapter.position, contentRevision: S.chapter.revision, baseRevision: base };
        S.conflict = null; closeModal(true); await saveNow();
        if (S.chapter && S.chapter.dirty && !S.chapter.offline) toast('保存未完成，请再试一次。');
      } catch (e) { toast(e.message); button.disabled = false; button.textContent = old; }
    }
    async function probeServerBaseline(bookId, chapter) {
      try { const ch = await api('/api/v1/chapter', { bookId, index: chapter.index, position: 0 });
        if (ch.revision === chapter.revision) return ch.progressRevision; } catch (_) {}
      return null;
    }
    async function goChapter(delta) {
      if (!S.chapter || !S.current) return; const target = S.chapter.index + delta, total = S.current.cat.chapters.length;
      if (target < 0 || target >= total) return;
      await flushBeforeLeave();
      await loadChapter(target, 0);
    }
    function showOffline(targetIndex) {
      const through = offlineThrough();
      const panel = el('section', { class: 'sheet center', role: 'dialog', 'aria-modal': 'true', 'aria-label': '连接中断' });
      panel.append(el('h2', { text: '与手机的连接中断了' }),
        el('p', { text: '当前页面仍可阅读已接收的章节。重新连接前，不能取新章节或把进度保存到手机。', style: 'color:var(--muted);font-size:14px;line-height:1.75' }),
        el('div', { class: 'relay' }, el('strong', { text: '离线可读至第 ' + (through + 1) + ' 章' }), el('p', { text: '第 ' + (targetIndex + 1) + ' 章尚未接收。' })),
        el('div', { class: 'choices' },
          el('button', { class: 'btn', text: '继续读已接收的章节', onClick: () => { closeModal(true); if (S.chapter) { S.chapter.offline = true; updateSyncUI(); } } }),
          el('button', { class: 'btn quiet', text: '重新连接手机', onClick: reconnectAfterUnauthorized })));
      setModal(panel);
      if (S.chapter) { S.chapter.offline = true; updateSyncUI(); }
    }
    function prefetchAround(index) {
      if (!S.current || !S.settings.prefetch) return;
      const bookId = S.current.book.id, next = S.current.cat.chapters.length;
      for (const offset of [1, 2]) {
        const i = index + offset; if (i >= next) continue; const key = bookId + ':' + i;
        if (S.cache.has(key) || S.prefetching.has(key)) continue; S.prefetching.add(key);
        S.prefetchQueue = S.prefetchQueue.then(async () => {
          try {
            const p = await api('/api/v1/chapter', { bookId, index: i, position: 0 }, { timeout: 20000 });
            if (S.current && S.current.book.id === bookId) cachePut(i, { ...p, pinned: false });
          } catch (_) {} finally { S.prefetching.delete(key); }
        });
      }
    }
    function showCatalog() {
      if (!S.current || !S.chapter) return;
      const panel = el('aside', { class: 'catalog-panel', role: 'dialog', 'aria-modal': 'true', 'aria-label': '目录' });
      const titles = S.current.cat.chapters, current = S.chapter.index, chunk = 60;
      const input = el('input', { type: 'search', placeholder: '搜索章节', 'aria-label': '搜索章节' });
      const list = el('div', { class: 'catalog-list' });
      const head = el('div', { class: 'catalog-head' }, el('h2', { text: '目录' }), el('span', { class: 'catalog-count', text: '共 ' + titles.length + ' 章' }), input,
        el('button', { class: 'close', 'aria-label': '关闭目录', text: '×', onClick: closeModal }));
      const all = titles.map((t, i) => ({ t, i }));
      let rows = all, start = 0, end = 0;
      const openChapter = async row => { closeModal(true); await flushBeforeLeave(); await loadChapter(row.i, 0); };
      const render = () => {
        const nodes = rows.slice(start, end).map(row => el('button', {
          class: 'catalog-row', type: 'button', title: row.t, 'aria-current': row.i === current ? 'true' : null,
          onClick: () => openChapter(row)
        }, el('span', { text: row.t })));
        if (!rows.length) nodes.push(el('p', { class: 'empty', text: '没有匹配的章节。' }));
        list.replaceChildren(...nodes);
      };
      const loadAroundCurrent = () => {
        rows = all;
        const pos = rows.findIndex(row => row.i === current);
        if (pos >= 0) {
          start = Math.max(0, pos - 24);
          end = Math.min(rows.length, Math.max(start + chunk, pos + 36));
        } else { start = 0; end = Math.min(rows.length, chunk); }
        render(); list.scrollTop = 0;
        if (pos >= 0) setTimeout(() => {
          const target = list.querySelector('[aria-current=true]');
          if (target) list.scrollTop = Math.max(0, target.offsetTop - list.clientHeight / 2 + target.offsetHeight / 2);
        }, 0);
      };
      list.addEventListener('scroll', () => {
        if (!rows.length) return;
        const atBottom = list.scrollTop + list.clientHeight >= list.scrollHeight - 120;
        if (atBottom && end < rows.length) { end = Math.min(rows.length, end + chunk); render(); return; }
        if (list.scrollTop <= 80 && start > 0) {
          const beforeHeight = list.scrollHeight, beforeTop = list.scrollTop;
          start = Math.max(0, start - chunk); render();
          list.scrollTop = beforeTop + (list.scrollHeight - beforeHeight);
        }
      }, { passive: true });
      input.addEventListener('input', () => {
        const q = input.value.trim().toLocaleLowerCase();
        rows = q ? all.filter(row => row.t.toLocaleLowerCase().includes(q)) : all;
        start = 0; end = Math.min(rows.length, chunk); render(); list.scrollTop = 0;
      });
      panel.append(head, list);
      setModal(panel);
      loadAroundCurrent();
    }
    function showSettings(focusRelay = false) {
      if (!S.current || !S.chapter) return;
      const sheet = el('aside', { class: 'settings-card', role: 'dialog', 'aria-modal': 'true', 'aria-label': '阅读设置' });
      const close = el('button', { class: 'close', 'aria-label': '关闭设置', text: '×', onClick: closeModal });
      const rebuild = () => { const top = sheet.scrollTop; paintSettings(sheet, close, rebuild); sheet.scrollTop = top; };
      paintSettings(sheet, close, rebuild);
      setModal(sheet);
      if (focusRelay) setTimeout(() => sheet.querySelector('.relay')?.scrollIntoView({ block: 'nearest' }), 0);
    }
    function paintSettings(sheet, close, rebuild) {
      const s = S.settings;
      const prefRow = (label, ...controls) => el('div', { class: 'pref-row' }, el('span', { class: 'pref-label', text: label }), el('div', { class: 'pref-control' }, ...controls));
      const pick = (label, active, action) => el('button', { class: 'choice', type: 'button', 'aria-pressed': String(active), text: label, onClick: action });
      const commitAppearance = () => { applySettings(); applySettingsToReader(); rebuild(); };
      const swatches = el('div', { class: 'swatches' }, themes.map(theme => el('button', {
        class: 'swatch swatch-' + theme.id, type: 'button', title: theme.title, 'aria-label': '阅读主题：' + theme.title,
        'aria-pressed': String(s.theme === theme.id),
        onClick: () => { s.theme = theme.id; commitAppearance(); }
      }, s.theme === theme.id ? svgIcon('check') : (theme.id === 'night' ? svgIcon('moon') : null))));
      const fonts = el('div', { class: 'choices' }, families.map(family => pick(family.title, s.family === family.id, () => { s.family = family.id; commitAppearance(); })));
      const adjustSize = delta => { s.size = clampNum(s.size + delta, 15, 32, defaults.size); commitAppearance(); };
      const size = el('div', { class: 'stepper', role: 'group', 'aria-label': '正文字号' },
        el('button', { type: 'button', text: 'A-', 'aria-label': '减小字号', disabled: s.size <= 15, onClick: () => adjustSize(-1) }),
        el('output', { text: String(s.size), 'aria-label': '当前字号 ' + s.size }),
        el('button', { type: 'button', text: 'A+', 'aria-label': '增大字号', disabled: s.size >= 32, onClick: () => adjustSize(1) }));
      const weightNames = ['常规', '微粗', '中粗', '加粗', '特粗'];
      const weights = el('div', { class: 'choices' }, [400, 500, 600, 700, 800].map((value, index) => el('button', {
        class: 'choice weight-choice', type: 'button', title: '文字粗细：' + weightNames[index], 'aria-label': '文字粗细：' + weightNames[index],
        'aria-pressed': String(s.weight === value), style: 'font-weight:' + value, text: 'A',
        onClick: () => { s.weight = value; commitAppearance(); }
      })));
      const widths = el('div', { class: 'choices' }, [{ value: 0, title: '自动' }, { value: 640, title: '640' }, { value: 800, title: '800' }, { value: 900, title: '900' }, { value: 1000, title: '1000' }]
        .map(option => pick(option.title, s.width === option.value, () => { s.width = option.value; commitAppearance(); })));
      const toggleRow = (key, label, hint) => prefRow(label,
        el('button', { class: 'switch', type: 'button', role: 'switch', 'aria-label': label, 'aria-checked': String(!!s[key]), onClick: () => {
          s[key] = !s[key]; applySettings();
          if (key === 'prefetch' && s.prefetch && S.chapter) prefetchAround(S.chapter.index);
          rebuild();
        } }, el('span')),
        el('span', { class: 'pref-hint', text: hint }));
      sheet.replaceChildren(
        el('div', { class: 'settings-head' }, el('h2', { text: '设置' }), close),
        prefRow('阅读主题', swatches),
        prefRow('正文字体', fonts),
        prefRow('字体大小', size),
        prefRow('文字粗细', weights),
        prefRow('页面宽度', widths),
        toggleRow('prefetch', '自动预取', '后台预取后续两章'),
        toggleRow('showProgress', '阅读进度', '底部显示本章阅读百分比'));
      if (S.current && S.chapter) {
        const through = offlineThrough(), total = S.current.cat.chapters.length;
        const relay = el('div', { class: 'pref-row relay' });
        const progressLine = el('p', { id: 'batch-status', text: '离线可读至第 ' + (through + 1) + ' / ' + total + ' 章' });
        const choices = el('div', { class: 'choices' });
        for (const n of [10, 20, 50, 100]) choices.append(el('button', { class: 'choice', type: 'button', text: '接收 ' + n + ' 章', disabled: !!S.batch, onClick: () => downloadNext(n, progressLine, relay, rebuild) }));
        relay.append(el('span', { class: 'pref-label', text: '离线接力' }), el('div', { class: 'pref-control relay-control' }, choices, progressLine));
        sheet.append(relay);
      }
    }
    function applySettingsToReader() { /* CSS variables update the rendered chapter without replacing the DOM or losing the anchor. */ if (S.chapter) { S.suppressScroll = true; const pos = S.chapter.position; setTimeout(() => { positionSideRail(); restoreAnchor(pos); S.ignoreScrollUntil = performance.now() + 240; setTimeout(() => { updatePositionFromScroll(false); S.suppressScroll = false; updateMobileHeadVisibility(); positionSideRail(); }, 60); }, 0); } }
    async function downloadNext(limit, statusLine, relay, rebuild) {
      if (S.batch) return; const start = S.chapter.index + 1, end = Math.min(S.current.cat.chapters.length - 1, start + limit - 1);
      if (start > end) { statusLine.textContent = '已经是最后一章。'; return; }
      const job = { cancelled: false, done: 0, total: end - start + 1 }; S.batch = job;
      for (let i = start; i <= end; i++) {
        if (job.cancelled || !S.current || !S.chapter) break;
        statusLine.textContent = '正在接收第 ' + (i + 1) + ' 章（' + job.done + '/' + job.total + '）…';
        if (!S.cache.has(cacheKey(i))) {
          try { const p = await api('/api/v1/chapter', { bookId: S.current.book.id, index: i, position: 0 }, { timeout: 30000 }); if (!cachePut(i, { ...p, pinned: true })) { statusLine.textContent = '页面缓存已满，只可读到第 ' + (offlineThrough() + 1) + ' 章'; S.batch = null; return; } }
          catch (e) { S.batch = null; statusLine.textContent = e.network ? '连接中断，已接收至第 ' + (offlineThrough() + 1) + ' 章。' : e.message; updateOfflineInfo(); if (e.status === 401) { reconnectAfterUnauthorized(); return; } }
        }
        job.done++; updateOfflineInfo(); updateSyncUI();
      }
      const reached = offlineThrough(); statusLine.textContent = job.cancelled ? '已停止接收，可读至第 ' + (reached + 1) + ' 章' : '离线可读至第 ' + (reached + 1) + ' 章';
      S.batch = null; updateOfflineInfo();
    }
    window.addEventListener('scroll', () => {
      updateMobileHeadVisibility();
      if (!S.current || !S.chapter || S.suppressScroll || performance.now() < S.ignoreScrollUntil) return;
      clearTimeout(S.scrollTimer);
      S.scrollTimer = setTimeout(() => { updatePositionFromScroll(true); }, 140);
    }, { passive: true });
    window.addEventListener('resize', () => { updateMobileHeadVisibility(); positionSideRail(); });
    window.addEventListener('beforeunload', e => {
      if (S.chapter && S.chapter.dirty && S.writable) { e.preventDefault(); e.returnValue = ''; }
    });
    function toggleFullscreen() {
      const doc = document, target = document.documentElement;
      const active = doc.fullscreenElement || doc.webkitFullscreenElement;
      if (active) {
        const exit = doc.exitFullscreen || doc.webkitExitFullscreen;
        if (exit) { try { const result = exit.call(doc); if (result && result.catch) result.catch(() => {}); } catch (_) {} }
        return;
      }
      const request = target.requestFullscreen || target.webkitRequestFullscreen;
      if (!request) { toast('当前浏览器不支持网页全屏。'); return; }
      try {
        const result = request.call(target);
        if (result && result.catch) result.catch(() => toast('浏览器未允许全屏，请再按一次 F11 或使用浏览器菜单。'));
      } catch (_) { toast('浏览器未允许全屏。'); }
    }
    document.addEventListener('keydown', e => {
      if (e.key === 'F11') { e.preventDefault(); toggleFullscreen(); return; }
      if (!S.current || !S.chapter || e.altKey || e.ctrlKey || e.metaKey) return;
      if (e.key === 'Escape' && S.modal && S.modal.dataset.locked !== 'true') { e.preventDefault(); closeModal(); return; }
      if (document.querySelector('.overlay')) return;
      const tag = (e.target && e.target.tagName) || '';
      if (/INPUT|TEXTAREA|SELECT/.test(tag)) return;
      if (e.key === 'ArrowLeft') { e.preventDefault(); goChapter(-1); }
      else if (e.key === 'ArrowRight') { e.preventDefault(); goChapter(1); }
      else if (e.key === 'ArrowUp' || e.key === 'ArrowDown') {
        e.preventDefault();
        const distance = Math.max(240, window.innerHeight * 0.78);
        const limit = Math.max(0, document.documentElement.scrollHeight - window.innerHeight);
        const next = Math.min(limit, Math.max(0, window.scrollY + (e.key === 'ArrowUp' ? -distance : distance)));
        jumpTo(next);
      }
    });
    window.addEventListener('pagehide', () => {
      if (!S.chapter || !S.chapter.dirty || !S.writable || !S.current) return;
      try {
        const body = JSON.stringify({ bookId: S.current.book.id, index: S.chapter.index, offset: S.chapter.position, contentRevision: S.chapter.revision, baseRevision: S.chapter.baseRevision });
        fetch('/api/v1/progress', { method: 'POST', keepalive: true, headers: { 'Content-Type': 'application/json' }, body });
      } catch (_) {}
    });
    applySettings();
    showConnect('正在连接手机…');
    refreshSession();
    })();
    """#
}
