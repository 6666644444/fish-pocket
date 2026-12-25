// Only opt out for whole, clearly conversational messages. A greeting
// inside a task, quoted material, data, an attachment or a continuation
// like "继续" leaves the full range of presentation choices to the model.
// No text is saved and no model, tool or template is selected here.
const conversationalClauses = [
  /^(?:早[安哇]?|早上好|午安|晚安|晚上好|你好|嗨+|哈[啰喽囉]|你?(?:在吗|在嗎|在幹嘛|在干嘛|在做什么|睡了吗)|明天见|再见|拜拜|谢谢你?|辛苦了|爱你|愛你|想你|我想你|我爱你|我愛你|抱抱|哈+|嗯+|[呜嗚]+)[啦了哦啊呀呢嘛吧哇噢喔~]*$/u,
  /^(?:我|今天|最近|现在|現在|今晚|心里|心裡|感觉|覺得|觉得|真的|有点|有点儿|有點|好|很|太|特别|不太){0,6}(?:累|难过|難過|难受|難受|委屈|孤单|孤單|孤独|寂寞|伤心|傷心|想哭|想你|想睡|困|开心|開心|紧张|焦虑|害怕|烦|煩|不开心|不開心|睡不着|睡不著)[了啊呀呢啦哦哎]*$/u,
  /^(?:你|我|可以|能不能|能|只想|想要|想|请|請|和你|跟你|来|來|陪我|陪陪我|一起){0,5}(?:陪陪我|陪我|聊聊天|聊聊|聊天|说说话|说会儿?话|說說話|抱抱我?|安慰我|哄哄我|听我说|聽我說|待|坐|待着)(?:一?会儿?|一?會兒?|一下|一阵子)?(?:好吗|好嗎|好不好|可以吗|吗|嗎|嘛|吧|呀|啊)?$/u,
  /^(?:一起|请|帮我|给我|再|把|将|这个|这段|這個|這段|一个|个|接着|继续|讲|写|说|續寫|续写){0,6}(?:故事|睡前故事|小说|小說|童话|诗)(?:接着|继续|讲|说|写|下去|吧|呀|吗){0,5}$/u,
  /^(?:hi|hello|hey|good ?(?:morning|night|evening)|see you(?: tomorrow)?|thank(?:s| you)|i (?:miss|love) you|i(?:'m| am| feel) (?:so |a bit )?(?:sad|lonely|tired|upset)|(?:can (?:we|you) |please )?(?:chat|talk|keep me company|tell me a story)|おはよう|こんばんは|おやすみ(?:なさい)?|こんにちは|ありがとう|안녕(?:하세요)?|잘 자|hola|buenas noches|buenos días|gracias)$/iu,
];

export function conversationOnly(message, addressedToBot) {
  const parts = message.content;
  if (!Array.isArray(parts) || parts.length !== 1 || parts[0]?.type !== 'text') return false;
  const text = parts[0].text;
  if (typeof text !== 'string' || text.length > 256 || !text.trim() || /\p{N}/u.test(text)) return false;
  const clauses = text.normalize('NFKC')
    .replace(/[\p{Extended_Pictographic}\p{Emoji_Modifier}\u200d\ufe0f]/gu, ' ')
    .split(/[,.!?。;、…\n]+/u).map(s => s.trim()).filter(Boolean);
  // Check the rest first. Resolve a potential salutation only for an
  // otherwise social message, never discard an arbitrary leading task.
  const social = s => conversationalClauses.some(pattern => pattern.test(s));
  if (!clauses.length) return true; // Emoji or punctuation only.
  if (!clauses.slice(1).every(social)) return false;
  return social(clauses[0]) || (clauses.length > 1 && addressedToBot?.(clauses[0]) === true);
}

// Static, cacheable and shared by ordinary, private Bot and learning tasks.
// No provider switch, second inference, tool registration or reader state.
// scripts/test/intelligent-layout-portable.sh decodes this exact example with Swift.
export const LAYOUT_EXAMPLE = {
  version: 1, fallback: '每件 5 元，2 件共 10 元。',
  root: { type: 'stack', children: [
    { type: 'slider', id: 'n', label: '件数', min: 1, max: 10, step: 1, value: 2 },
    { type: 'metric', label: '合计（元）', value: { '=': 'n*5' } },
  ] },
};

export const LAYOUT_GUIDE = [
  '可选排版。闲聊、陪伴、创作无此需求时不适用。不改变角色、语气、详略和顺序。遵守指定格式和学习模式，折叠区也不泄题。',
  '图表、交点、试算优先正文 firefly-view 围栏（plot+slider+metric），无需 show_view、HTML、写文件、执行命令或脚本量字节查语法。题干完整时不为制卡重载技能、切模式或查库。指定资料照查。',
  '缺数据询问或标假设。严格 JSON，绑定交互，fallback 写初值及独立说明：',
  '```firefly-view', JSON.stringify(LAYOUT_EXAMPLE), '```',
  '必填 type，限以下字段。stack(children≤12，根可加 title)，row(children≤4)，text/callout(text)，metric(label,value,caption?)，progress(percent 数字0–100,label?)，table(columns:[{label}]≤6,rows:[[值]]≤12)，timeline(items:[{label?,title,detail?}]≤12)。',
  'chart(kind:bar/line/area/hbar/donut,categories:[唯一名称]≤20,series:[{name,values:[等长数值]}]≤4)，donut 单组非负常数且和>0。plot(min,max,xLabel?,yLabel?,series:[{name,y:{"=":"sin(x)"}}]≤2)，x 为横坐标。水平线 y:{"=":"a"} 与 slider a 并列放根 stack 可拖动。diagram(summary,shapes:[{kind,x,y,…}]≤48)，坐标0–1，line 加 x2,y2，rect 加 width,height，circle 加 radius。',
  'slider/number(id,label,min,max,step,value,unit?)，toggle(id,label,value:布尔)，choice(id,label,options:[{label,value}]2–8)，details(id,title,children,value?:布尔)，tabs(id,options:[{label,value,children}]2–4)。id和选项值用唯一英文标识符，避开 x/true/false。',
  '题及fallback选项分行，自测用choice和details。公式只引用本卡输入，单引号内只写英文选项值，中文用text。',
  '值如 {"=":"mode==\'sale\'?8:10"}。四则、比较、?:、min/max/abs/floor/ceil/sqrt/pow/round/clamp/fixed/format/percent/sin/cos/exp/log、pmt(本金,期利率,正整数期数)，月供 format(pmt(p,r/1200,y*12),2)，r 为年利率百分数。',
  '每段≤4卡，每卡≤12 KiB、32节点、深6、12输入（含折叠与标签），children≤12，公式≤120字节，fallback≤768字节，重组件≤6，表格格数(含表头)、图表点、时间线条目和图形合计≤256，plot 每条曲线计81点。本机计算，不回传；禁止 HTML、脚本、网络、文件访问、敏感输入和发送。提交仅用已授权的 show_view，否则提问。',
  '聊天定制交互：仅组件不足且show_view 可用时直接一次调用，用离线html片段和summary，复用主题，不先写文件或跑脚本检查。保存作品才用learning_visualize。show_view 标题与 view JSON≤8192 UTF-8字节，超限换组件或正文，勿反复重试。',
].join('\n');
