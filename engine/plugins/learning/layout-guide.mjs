// Static, cacheable and shared by ordinary, private Bot and learning turns.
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
  '按需用 Markdown、对比表、时间线或趋势图。缺数据先问或注明假设，勿捏造。',
  '图表、函数交点和可调试算优先随正文直接输出 firefly-view 围栏（如 plot+slider+metric），无需 show_view、HTML 或跑脚本量字节、查语法。定制动画可用网页。',
  '承诺交互须当次给控件并绑定结果。严格 JSON，fallback 写初值和独立可读的说明。例：',
  '```firefly-view', JSON.stringify(LAYOUT_EXAMPLE), '```',
  '必填 type，限以下字段。stack(children≤12，根可加 title)，row(children≤4)，text/callout(text)，metric(label,value,caption?)，progress(percent 数字0–100,label?)，table(columns:[{label}]≤6,rows:[[值]]≤12)，timeline(items:[{label?,title,detail?}]≤12)。',
  'chart(kind:bar/line/area/hbar/donut,categories:[不重复名称]≤20,series:[{name,values:[等长数值]}]≤4)，donut 仅一组非负常数且总和>0。plot(min,max,xLabel?,yLabel?,series:[{name,y:{"=":"a*sin(x)"}}]≤2)，x 是局部横坐标，a 须有输入。diagram(summary,shapes:[{kind,x,y,…}]≤48)，坐标0–1，line 加 x2,y2，rect 加 width,height，circle 加 radius。',
  'slider/number(id,label,min,max,step,value,unit?)，toggle(id,label,value:布尔)，choice(id,label,options:[{label,value}]2–8)，details(id,title,children,value?:布尔)，tabs(id,options:[{label,value,children}]2–4)。id 唯一、选项值不重复，均用英文标识符，避开 x/true/false。',
  '练习题及fallback选项分行，自测用choice和details。公式只引用本卡输入，单引号内只写英文选项值，中文用静态text。',
  '显示值可用 {"=":"mode==\'sale\'?8:10"} 引用本卡输入。可用四则、比较、?:、min/max/abs/floor/ceil/sqrt/pow/round/clamp/fixed/format/percent/sin/cos/exp/log、pmt(本金,每期小数利率,正整数期数)，月供如 format(pmt(p,r/1200,y*12),2)，r 为年利率百分数。',
  '每段最多4卡，每卡≤12 KiB、32节点、深6、12输入（含折叠与标签），每组 children≤12，单公式≤120字节，fallback≤768字节。每卡≤6个重组件，表格格数(含表头)、图表点、时间线条目和图形合计≤256，plot 每条曲线计81点。仅本机计算，不回传；禁止 HTML、脚本、网络、文件访问、敏感输入和发送操作。需要提交时仅在已授权且可用时用 show_view，否则直接提问。',
  'show_view 标题与 view JSON 合计≤8192 UTF-8字节。首稿留余量，超限换组件或正文，勿反复重试。',
].join('\n');
