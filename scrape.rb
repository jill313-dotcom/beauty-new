# 读取乐天、新罗免税店彩妆类「按新品排序」的前 60 件，写入 data.json
require 'json'
require 'cgi'
require 'open3'
require 'tmpdir'
require 'time'
Encoding.default_external = Encoding::UTF_8

LIMIT = 60   # 每家每次读取的件数
KEEP  = 150  # 每家最多保留的件数
FILE  = File.join(__dir__, 'data.json')
TMP   = Dir.mktmpdir

def curl(url, jar:, referer: nil, form: nil)
  cmd = ['curl', '-sS', '--fail', '--compressed', '-m', '60', '--retry', '2', '--retry-delay', '10',
         '-b', jar, '-c', jar]
  cmd += ['-e', referer, '-H', 'X-Requested-With: XMLHttpRequest'] if referer
  (form || {}).each { |k, v| cmd += ['--data-urlencode', "#{k}=#{v}"] }
  out, err, st = Open3.capture3(*cmd, url)
  raise "读取失败：#{err.strip[0, 200]}" unless st.success?
  out.force_encoding('UTF-8').scrub
end

def text(s)
  CGI.unescapeHTML(s.to_s.gsub(/<[^>]*>/, '')).gsub(/\s+/, ' ').strip
end

def money(n)
  '$' + format('%.2f', n).sub(/\.?0+\z/, '')
end

def lotte(known)
  jar  = File.join(TMP, 'lotte')
  page = 'https://chn.lottedfs.cn/kr/display/category/first?dispShopNo1=10031767&treDpth=1'
  curl(page, jar: jar)
  sleep 3
  html = curl("https://chn.lottedfs.cn/kr/search/searchShopAjax?collection=GOODS&shopSchYn=Y&startCount=0&listCount=#{LIMIT}&sort=DATE%2FDESC&clickPoint=B003&tcatCD=10031767&curPageNo=1", jar: jar, referer: page)
  items = html.split(/(?=<a [^>]*class="unit_link)/).drop(1).map do |c|
    id, op = c[/data-prdno="(\d+)"/i, 1], c[/data-prdoptno="(\d+)"/i, 1]
    price = text(c[/class="price02">(.*?)<\/strong>/m, 1])[/\$[\d,.]+/] || text(c[/class="price01">(.*?)<\/span>/m, 1])[/\$[\d,.]+/]
    next unless id && op
    url = "https://chn.lottedfs.cn/kr/product/productDetail?prdNo=#{id}&prdOptNo=#{op}"
    { 's' => '乐天', 'b' => text(c[/class="brand">(.*?)<\/span>/m, 1]), 'n' => text(c[/class="name">(.*?)<\/span>/m, 1]),
      'p' => price.to_s, 'r' => known.dig(url, 'r').to_s, 'u' => url, 'i' => CGI.unescapeHTML(c[/<img[^>]*\ssrc="(https:[^"]+)"/, 1].to_s) }
  end.compact
  # 编号只在详情页，没有编号的新商品才读一次；同时最多 3 个请求
  todo = Queue.new
  items.each { |x| todo << x if x['r'].empty? }
  3.times.map do |w|
    Thread.new do
      own = File.join(TMP, "lotte#{w}")
      while (x = (todo.pop(true) rescue nil))
        begin
          raw = curl(x['u'], jar: own)[/"erpRefNo":("(?:[^"\\]|\\.)*")/, 1]
          x['r'] = JSON.parse("[#{raw}]")[0].strip if raw
        rescue StandardError => e
          warn "乐天编号没读到：#{x['u']} #{e.message}"
        end
        sleep 1
      end
    end
  end.each(&:join)
  items
end

def shilla(_known)
  jar  = File.join(TMP, 'shilla')
  page = 'https://www.shilladutyfree.cn/estore/kr/zh/c/2'
  token = curl(page, jar: jar)[/CSRFToken[^0-9a-f]{1,40}([0-9a-f-]{36})/, 1] or raise '页面结构变了（没有找到 token）'
  (0...LIMIT / 30).flat_map do |n|
    sleep 5 # 网站要求的间隔
    q = { category: '', sort: 'newArrival', size: '30', page: n, text: '', within: '', query: 'allCategories:2',
          condition: { brand: [], specialPriceYnOption: false } }
    JSON.parse(curl('https://www.shilladutyfree.cn/estore/kr/zh/ajaxProducts', jar: jar, referer: page,
                    form: { 'json' => q.to_json, 'CSRFToken' => token }))['results'].map do |x|
      pr = x['userPrice'] || {}
      # 和官网一样：不公开折扣的品牌显示原价
      amount = x['brandIsDcPriceDisp'] ? (pr['discountPrice'] || pr['salePrice']) : pr['salePrice']
      { 's' => '新罗', 'b' => text(x['brandDisplayName'] || x['brandName']), 'n' => text(x['productNameForDisp'] || x['name']),
        'p' => amount ? money(amount) : '', 'r' => x['refNo'].to_s.strip, 'u' => "https://www.shilladutyfree.cn/estore/kr/zh/p/#{x['code']}",
        'i' => x.dig('galleryImages320X', 0, 'url').to_s }
    end
  end
end

old = File.exist?(FILE) ? JSON.parse(File.read(FILE)) : { 'shops' => {}, 'items' => [] }
now = Time.now.utc.iso8601
shops, items, good = {}, [], 0
jobs = { '乐天' => :lotte, '新罗' => :shilla }.map do |name, fn|
  known = old['items'].select { |x| x['s'] == name }.map { |x| [x['u'], x] }.to_h
  t = Thread.new { send(fn, known) }
  t.report_on_exception = false
  [name, t]
end
jobs.each do |name, job|
  before = old['items'].select { |x| x['s'] == name }
  known  = before.map { |x| [x['u'], x] }.to_h
  begin
    got = job.value.uniq { |x| x['u'] }
    ok = got.count { |x| !x['n'].empty? && !x['b'].empty? && !x['p'].empty? && !x['i'].empty? }
    raise "只读到 #{ok}/#{got.size} 件完整商品，页面结构可能变了" if ok < 20 || ok < got.size * 0.8
    fresh = got.reject { |x| known[x['u']] }.size
    # t = 第一次看到的时间，k = 当时在新品列表里的位置
    got.each_with_index { |x, k| x['t'], x['k'] = known[x['u']] ? known[x['u']].values_at('t', 'k') : [now, k] }
    urls = got.map { |x| x['u'] }
    all = got + before.reject { |x| urls.include?(x['u']) }
    items += all.sort_by { |x| [-Time.parse(x['t']).to_i, x['k']] }.first(KEEP)
    shops[name] = { 'at' => now, 'ok' => true }
    good += 1
    puts "#{name}：读到 #{got.size} 件，新出现 #{fresh} 件，没有编号 #{got.count { |x| x['r'].empty? }} 件"
  rescue StandardError => e
    warn "#{name} 失败，保留旧数据：#{e.message}"
    items += before
    shops[name] = { 'at' => old.dig('shops', name, 'at'), 'ok' => false }
  end
end
File.write(FILE, JSON.generate('checked' => now, 'shops' => shops, 'items' => items).gsub('},{', "},\n{") + "\n")
abort '两家都没有读到' if good.zero?
