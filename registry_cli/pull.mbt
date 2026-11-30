///|
/// 一次拉取的可调项。
pub struct PullOptions {
  /// 目标平台；缺省取 `linux` + 当前编译架构（见 `host_platform`）
  platform : @oci_spec.Platform?
  /// `http://` + 跳过证书校验（命名与原版 docker 的 `--tls-verify=false` 语气一致）
  insecure : Bool
  /// 显式 token；缺省读 `DIVE_REGISTRY_TOKEN`
  token : String?
  /// 拉取进度（写 stderr / 画进度条由调用方负责，这里只回调事实）
  on_progress : ((PullEvent) -> Unit)?
  /// 每次报完进度后的「立刻画一下」：回调是同步的、写终端是 async 的，
  /// 不把这一格送到 async 上下文里，进度条就只能等下一层才动
  on_tick : (() -> Unit noraise)?
  /// 边下边写盘：层落到临时目录里的文件上，内存不随镜像体积涨。
  ///
  /// 代价是「一次磁盘写 + 一次磁盘读」——OCI layout 直接把它抄过去，
  /// docker-archive 则要读回来解压。换来的是 700MB 的层不再要求一整块内存。
  stream_to_disk : Bool
  /// 同时在途的层数。1 = 老行为（逐层串行），0 也按 1 处理。
  ///
  /// 并发只对「多层小层」有收益：单层镜像一点不快，
  /// 省下来的大头是 CDN 的每连接限速与首字节延迟，不是带宽。
  concurrency : Int32
  /// 临时目录的父目录；缺省用系统临时目录。
  /// 给了就落在 `{parent}/dive-*`，一次拉取的东西全在同一个可见的目录里
  staging_parent : String?
}

///|
/// 缺省值：本机平台、https、无 token、不打进度。
pub fn PullOptions::new(
  platform~ : @oci_spec.Platform? = None,
  insecure~ : Bool = false,
  token~ : String? = None,
  on_progress~ : ((PullEvent) -> Unit)? = None,
  on_tick~ : (() -> Unit noraise)? = None,
  concurrency~ : Int32 = 4,
  stream_to_disk~ : Bool = true,
  staging_parent~ : String? = None,
) -> PullOptions {
  {
    platform,
    insecure,
    token,
    on_progress,
    on_tick,
    concurrency,
    stream_to_disk,
    staging_parent,
  }
}

///|
pub impl Show for PullOptions with fn to_string(self) {
  "PullOptions(insecure=\{self.insecure}, concurrency=\{self.concurrency}, stream_to_disk=\{self.stream_to_disk}, staging_parent=\{self.staging_parent})"
}

///|
pub extend PullOptions with Show::{to_string, output}

///|
/// 拉下来的一个 blob：`digest` 是它自称的身份，`data` 是校验过的字节。
///
/// `data` 是**可选**的：走流式落盘时字节直接进了 `path` 上的文件，
/// 内存里只留 digest 与大小。这样 700MB 的层不会再要求一整块连续内存，
/// 下游（打包、分析）改成按路径流式读。
#derive(Eq, Debug)
pub(all) struct PulledBlob {
  media_type : String
  digest : String
  /// 读进内存的那份字节；`None` 表示字节在 `path` 上。
  /// 可写：`spill_layers_to_disk` 会把内存里的一份搬到磁盘上再清空它
  mut data : Bytes?
  /// 压缩后的大小（manifest 里报的那个）
  mut size : Int64
  /// 流式落盘时字节所在的文件；`None` 表示在 `data` 里。
  /// 生命周期跟着 `RemoteImage`：`discard_image` 会把它删掉
  mut path : String?
}

///|
/// 一个「字节都在内存里」的 blob（测试、小 blob、老调用方的写法）。
pub fn PulledBlob::in_memory(
  media_type~ : String,
  digest~ : String,
  data~ : Bytes,
) -> PulledBlob {
  {
    media_type,
    digest,
    data: Some(data),
    size: data.length().to_int64(),
    path: None,
  }
}

///|
/// 这个 blob 的字节：内存里那份，或者从 `path` 上按需读回来。
///
/// 只在「小 blob」与测试里用：真按这个读 700MB 的层，等于把流式落盘又退回内存。
pub async fn PulledBlob::bytes(self : PulledBlob) -> Bytes raise RegistryError {
  match self.data {
    Some(data) => data
    None =>
      match self.path {
        Some(path) => {
          let data = @fs.read_file(path) catch {
            err => raise Io("\{path}: \{err.to_string()}")
          }
          data.binary()
        }
        None => raise Io("blob \{self.digest} has neither bytes nor a file")
      }
  }
}

///|
/// 压缩后的大小。流式落盘的 blob 由 `size` 记着，内存里的由 `data` 量出来。
pub fn PulledBlob::compressed_size(self : PulledBlob) -> Int64 {
  match self.data {
    Some(data) => data.length().to_int64()
    None => self.size
  }
}

///|
pub extend PulledBlob with Eq::{equal, not_equal}

///|
pub extend PulledBlob with @debug.Debug::{to_repr}

///|
/// 从 registry 拉下来的完整镜像：config + 层，全是**压缩后的原始 blob**。
///
/// 保持压缩是有意的：打包成 OCI layout 时直接原样落盘，
/// 打包成 docker-archive 时才解压——解压成本不该由「只是搬运」的用法来付。
#derive(Eq, Debug)
pub(all) struct RemoteImage {
  reference : ImageReference
  /// 选中的 manifest 的 media type（manifest 不是 index 时才有意义）
  media_type : String
  /// manifest 自身的 digest（index 里带出来的，或响应头给的）
  manifest_digest : String
  config : PulledBlob
  layers : Array[PulledBlob]
  /// 选中的平台（index 里有落到哪一项）
  platform : @oci_spec.Platform?
  /// 流式落盘时层所在的临时目录；`None` 表示字节都在内存里，无需清理。
  /// 可写：`spill_layers_to_disk` 可能在打包前才把目录建出来
  mut staging : String?
  /// 临时目录的父目录（`{parent}/dive-*` 的外层）；缺省落点时为 `None`
  /// （`spill_layers_to_disk` 中途才建目录时照着它走，见 `pull_with_client`）
  staging_parent : String?
  /// `staging` 这个目录这一次真的落进了东西吗。
  ///
  /// 「建了目录」与「往里写过字节」是两件事：目录在 `pull_with_client` 里
  /// 一开始就建好了，一层都没落地时它是个空壳。空壳归我们，随便删；
  /// 一旦有字节落进去，那些字节就是**别人手上正在用的东西**——层是按路径
  /// 相认的（`PulledBlob::path`），删掉目录就等于把 manifest 里还登记着的层
  /// 从脚下抽走（issue #133）。
  mut staging_used : Bool
}

///|
pub extend RemoteImage with Eq::{equal, not_equal}

///|
pub extend RemoteImage with @debug.Debug::{to_repr}

///|
/// 从远端 registry 拉一个镜像。
///
/// 链路就是 three 步，没有任何 daemon 参与：
/// `token → manifest(index 按平台选) → config + layers`。
pub async fn pull_image(
  reference : ImageReference,
  options~ : PullOptions = PullOptions::new(),
) -> RemoteImage raise RegistryError {
  let token = match options.token {
    Some(token) => Some(token)
    None => @env.get_env_var("DIVE_REGISTRY_TOKEN")
  }
  // `connect` 只在「信任根都攒不起来」时失败，「协议定错了」不会在这里报，
  // 而是拖到第一次 GET（见 `get_authorized`）。这里把两条信息都往下传：
  // `origin` 决定客户端自己的协议，也是取 blob / 换票 / 跟重定向时的兜底。
  let origin = transport_origin(reference.api_host(), options.insecure)
  let client = RegistryClient::connect(
    strip_scheme(origin),
    insecure=options.insecure,
    token~,
  ) catch {
    err => raise Network("cannot open a connection to \{origin}: \{err}")
  }
  let image = {
    errdefer client.close()
    pull_with_client(client, reference, fallback=origin, options~)
  }
  client.close()
  image
}

///|
/// 用给定客户端拉取（测试可借此注入本地 registry 的地址与 token）。
///
/// `fallback` 是「这台机器真的能走通的那个 origin」。调用方替 `client` 建连接时
/// 就知道它（`pull_image` 按 `--insecure-registry` 定的那个）；测试自己起的假
/// registry 是明文，也在这里说一声。401 → 换票时如果挑战里的 realm 连不上，
/// 就按它再试一次。
pub async fn pull_with_client(
  client : RegistryClient,
  reference : ImageReference,
  fallback~ : String = "",
  options~ : PullOptions = PullOptions::new(),
) -> RemoteImage raise RegistryError {
  let platform = match options.platform {
    Some(platform) => platform
    None => host_platform()
  }
  notify(options, Started(reference=reference.canonical()))
  let tag = reference.reference
  let path = "/v2/\{reference.repository}/manifests/\{tag}"
  let accept = manifest_accept_header()
  let reply = get_authorized(client, path, accept, reference, fallback~)
  if reply.status == 404 {
    raise NotFound(
      "\{reference.canonical()}: no manifest for \"\{tag}\" in \{reference.repository}",
    )
  }
  if reply.status != 200 {
    raise Network(
      "\{reference.canonical()}: manifest request answered \{reply.status}",
    )
  }
  // manifest 很小（几 KB），一次读完不心疼；层则一段一段读（见 `fetch_blob`）
  let manifest_body = reply.body
  // index 还是 manifest 看 Content-Type；头缺失时退回 body 里的 mediaType。
  // 不猜：真猜错会把 index 当 manifest 解析，症状是「config 字段是 undefined」
  let content_type = reply.header("content-type").unwrap_or("")
  let (manifest, manifest_digest, media_type, picked_platform) = choose_manifest(
    client, reference, reply, manifest_body, content_type, platform,
  )
  // 先把「要下多少」算出来：进度条没有总量就只能显示一个越滚越大的数字，
  // 用户依然不知道还要等多久（issue #97）
  let mut plan_bytes : Int64 = 0L
  for descriptor in manifest.layers {
    plan_bytes = plan_bytes + descriptor.size.to_int64()
  }
  notify(options, Plan(layers=manifest.layers.length(), bytes=plan_bytes))
  // 流式落盘的落点：放在临时目录，生命周期跟 `RemoteImage` 绑死
  let staging = if options.stream_to_disk {
    let directory = make_staging_dir(
      parent=options.staging_parent,
      prefix="dive-blobs-",
    )
    notify(options, Staged(directory~))
    Some(directory)
  } else {
    None
  }
  // 这次有没有字节真落进 `staging`。`false` 时那是个空壳，收掉它不伤任何人；
  // `true` 时它装着别人手上的层
  let used : Ref[Bool] = { val: false, }
  // 拉一半失败：空壳照收，落了东西就留着。
  //
  // 不能一律删：写进去的字节此刻可能正被按路径用着（`--save` 打包读的就是
  // `PulledBlob::path`），整棵清空等于把还没人读完的层从脚下抽走（issue #133）。
  // 收尾口径只有一处（`discard_image` 看 `staging_used`），这里跟着走。
  errdefer (match staging {
    Some(directory) => if !used.val { discard_directory(directory) }
    None => ()
  })
  let (config, layers) = fetch_all(
    client,
    reference,
    manifest,
    options~,
    plan_bytes~,
    fallback~,
    staging~,
    used~,
  )
  {
    reference,
    media_type,
    manifest_digest,
    config,
    layers,
    // 只有从 index 里挑出来的才算「平台已知」：直接给 manifest 时
    // 服务端没说是哪个平台，硬记成请求参数只会让报告说谎（见 `choose_manifest`）
    platform: picked_platform,
    staging,
    staging_parent: options.staging_parent,
    staging_used: used.val,
  }
}

///|
/// 把「还在内存里的」层字节搬到磁盘上，原地把 `data` 换成 `path`。
///
/// 为什么需要这一步：显式 `--jobs 1`（以及没有 `content-length` 的层）走的是
/// **读进内存**那条拉取路径，而 docker-archive 的打包要求层以未压缩字节出现。
/// 一个 700MB 的镜像于是变成「每一层各占一份压缩字节 + 一份解压结果」，
/// 在 3.7 GiB 内存的机器上就是被 OOM 杀掉——用户看到的却是
/// `writing .../image.tar` 之后一句 `No such file or directory`（issue #122：
/// 进程死在写盘中途，临时目录里的半成品随进程一起消失）。
///
/// 先落到 `dive-blobs-*` 再逐层释放：峰值是「一层压缩字节 + 一层解压字节」，
/// 不再随镜像层数累加。
pub async fn spill_layers_to_disk(
  image : RemoteImage,
) -> Unit raise RegistryError {
  let mut pending = image.staging
  for blob in image.layers {
    match blob.data {
      None => ()
      Some(data) => {
        let directory = match pending {
          Some(directory) => directory
          None => {
            // 落点跟着 `RemoteImage` 已有的那层走：`--save` 先落盘再打包时，
            // 落点该和归档在同一个目录下（`spill` 本身不知道该去哪儿）
            let created = make_staging_dir(
              parent=image.staging_parent,
              prefix="dive-blobs-",
            )
            image.staging = Some(created)
            pending = Some(created)
            created
          }
        }
        let path = staged_blob_path(directory, blob.digest)
        @fs.write_file(path, data) catch {
          err => raise Io("\{path}: \{err}")
        }
        blob.data = None
        blob.path = Some(path)
        blob.size = data.length().to_int64()
      }
    }
  }
}

///|
/// 收掉这次拉取留下的临时目录；删不掉就算了，它本来就在 `/tmp` 下。
///
/// **只收空壳**（见 `RemoteImage::staging_used`）。一个装着层的目录删掉，
/// 就等于把还没人读完、却已经按路径登记好的层从脚下抽走——issue #133 的现场：
/// `save_image` 按路径把层搬进 tar，中途一次收尾把目录清空，错误一路拖到
/// `[registry] parsing .../image.tar` 之后，以 `No such file or directory` 收场。
///
/// 进程退出时 `/tmp` 自己会收。留一点垃圾，好过删掉一份还要用的数据。
pub async fn discard_image(image : RemoteImage) -> Unit noraise {
  if image.staging_used {
    return
  }
  match image.staging {
    Some(directory) => discard_staging(directory, image.staging_parent)
    None => ()
  }
}

///|
/// 收掉一次拉取的临时目录，顺手收掉它外面那层（`.mdive/` 之类）。
///
/// 外层只在**空了**才删得掉：`--save` 的归档就落在同一条目录下，那时候
/// 这次 `rmdir` 会失败——这正是我们要的，产物归用户，不由我们替他决定去留。
async fn discard_staging(directory : String, parent : String?) -> Unit noraise {
  discard_directory(directory)
  match parent {
    Some(parent) => discard_if_empty(parent)
    None => ()
  }
}

///|
async fn discard_directory(directory : String) -> Unit noraise {
  try @fs.rmdir(directory, recursive=true) catch {
    _ => ()
  } noraise {
    _ => ()
  }
}

///|
/// 删一个空目录；里面还有东西就不动它（`rmdir` 自己会失败，这里咽掉即可）。
async fn discard_if_empty(directory : String) -> Unit noraise {
  try @fs.rmdir(directory) catch {
    _ => ()
  } noraise {
    _ => ()
  }
}

///|
/// 把 index 展开成真正的 manifest：平台匹配不到就报清楚「有哪几项可选」。
async fn choose_manifest(
  client : RegistryClient,
  reference : ImageReference,
  reply : HttpReply,
  manifest_body : Bytes,
  content_type : String,
  platform : @oci_spec.Platform,
) -> (@oci_spec.Manifest, String, String, @oci_spec.Platform?) raise RegistryError {
  let text = utf8(manifest_body)
  let header_digest = reply.header("docker-content-digest").unwrap_or("")
  let body_digest = @oci_spec.Digest::from_sha256(manifest_body).to_string()
  if @oci_spec.is_index_media_type(content_type) {
    let document = try @oci_spec.parse_document(text) catch {
      err =>
        raise Unsupported("index body is not valid JSON: \{err.to_string()}")
    } noraise {
      document => document
    }
    let index = match document {
      IndexDoc(index) => index
      other =>
        raise Unsupported(
          "server said index but the body is \{other.to_string()}",
        )
    }
    let chosen = select_platform(index, platform)
    // 子 manifest 一律按 digest 取：tag 会漂，digest 不会
    let child_path = "/v2/\{reference.repository}/manifests/\{chosen.digest}"
    let child = get_authorized(
      client,
      child_path,
      manifest_accept_header(),
      reference,
    )
    if child.status == 404 {
      raise NotFound(
        "platform manifest \{chosen.digest} is listed by the index but missing",
      )
    }
    if child.status != 200 {
      raise Network("manifest \{chosen.digest} answered \{child.status}")
    }
    let child_body = child.body
    let child_text = utf8(child_body)
    let manifest = parse_manifest(child_text)
    let media_type = child.header("content-type").unwrap_or("").to_string()
    return (
      manifest,
      non_empty_or(header_digest, body_digest),
      non_empty_or(media_type, chosen.media_type),
      // index 里那一项声明的平台才是权威：请求参数只是「想要什么」
      descriptor_platform(chosen),
    )
  }
  let manifest = parse_manifest(text)
  // 响应头优先：它才是 registry 认定的 digest（body 可能被重排过，但通常一致）
  (
    manifest,
    non_empty_or(header_digest, body_digest),
    non_empty_or(content_type.to_string(), manifest_media_type_of(manifest)),
    // 直接给 manifest：服务端没声明平台，config 里虽然有 architecture/os，
    // 但那是「镜像自称」，与「这个 tag 指向哪个平台」不是一回事，不填
    None,
  )
}

///|
fn descriptor_platform(
  descriptor : @oci_spec.Descriptor,
) -> @oci_spec.Platform? {
  descriptor.platform
}

///|
fn non_empty_or(primary : String, fallback : String) -> String {
  if primary.is_empty() {
    fallback
  } else {
    primary
  }
}

///|
fn manifest_media_type_of(manifest : @oci_spec.Manifest) -> String {
  match manifest.media_type {
    Some(media_type) => media_type
    None => @oci_spec.oci_manifest_media_type
  }
}

///|
fn parse_manifest(text : String) -> @oci_spec.Manifest raise RegistryError {
  let document = try @oci_spec.parse_document(text) catch {
    err => raise Unsupported("manifest is not valid JSON: \{err.to_string()}")
  } noraise {
    document => document
  }
  match document {
    @oci_spec.Manifest(manifest) => manifest
    other => raise Unsupported("expected a manifest, got \{other.to_string()}")
  }
}

///|
/// 在 index 里挑一个平台。
///
/// 优先精确匹配 os/arch/variant，其次忽略 variant，最后只有唯一候选才硬着头皮用。
/// 都不行就报错并**列出所有可选平台**——「manifest unknown」这种话
/// 除了让人去 Google 之外没有任何用处。
fn select_platform(
  index : @oci_spec.Index,
  platform : @oci_spec.Platform,
) -> @oci_spec.Descriptor raise RegistryError {
  let candidates : Array[@oci_spec.Descriptor] = []
  for descriptor in index.manifests {
    match descriptor.platform {
      // 没有 platform 的多半是 buildkit 的 attestation（`vnd.docker.reference.type`），
      // 选中它只会拿到一个空壳，所以跳过
      None => continue
      Some(entry_platform) =>
        if entry_platform.os == platform.os &&
          entry_platform.architecture == platform.architecture {
          candidates.push(descriptor)
        }
    }
  }
  if candidates.is_empty() {
    raise NotFound(
      "no \{platform.os}/\{platform.architecture} manifest in this index; available: \{describe_platforms(index)}",
    )
  }
  for descriptor in candidates {
    match descriptor.platform {
      Some(entry_platform) =>
        if entry_platform.variant == platform.variant {
          return descriptor
        }
      None => ()
    }
  }
  // 有 arch 没有 variant 歧义时直接用第一项（`linux/amd64` 多数镜像只有一个）
  candidates[0]
}

///|
fn describe_platforms(index : @oci_spec.Index) -> String {
  let parts : Array[String] = []
  for descriptor in index.manifests {
    match descriptor.platform {
      None => parts.push("<no platform>")
      Some(platform) =>
        parts.push(
          if platform.variant is Some(variant) {
            "\{platform.os}/\{platform.architecture}/\{variant}"
          } else {
            "\{platform.os}/\{platform.architecture}"
          },
        )
    }
  }
  if parts.is_empty() {
    "none"
  } else {
    parts.join(", ")
  }
}

///|
/// 拉 config 与所有层，**层序与 manifest 一致**（那是叠层顺序，属于语义，不能乱）。
///
/// 并发借的是 `@async` 的结构化并发：每层一个 `spawn` 拿到 `Task`，
/// 「并发跑、按原顺序取」正好对上「层序不能乱」；`Semaphore` 卡住在途层数，
/// 任务组退出时保证所有子任务都收尾，不留野连接。
///
/// **并发的是「谁在拉」，不是「一层的字节怎么读」**：真并行的前提是每条在途的层
/// 各占一条连接。`RegistryClient` 背后是一个 `@http.Client`，一次只服务一个请求
/// （单连接），两个任务共用它发请求会读到已经失效的 fd —— issue #97 的
/// `Bad file descriptor` 就是这个形状。所以并发时每层自己开一条，用完就关。
///
/// `concurrency <= 1` 时走原来的串行循环：共用一条连接，也是「怀疑并发」的退路。
async fn fetch_all(
  client : RegistryClient,
  reference : ImageReference,
  manifest : @oci_spec.Manifest,
  options~ : PullOptions,
  plan_bytes~ : Int64,
  fallback~ : String = "",
  staging~ : String? = None,
  /// 有字节落进 `staging` 就立起来（见 `RemoteImage::staging_used`）
  used~ : Ref[Bool] = { val: false, },
) -> (PulledBlob, Array[PulledBlob]) raise RegistryError {
  let in_flight = if options.concurrency < 1 { 1 } else { options.concurrency }
  if in_flight <= 1 {
    return fetch_all_serially(
      client,
      reference,
      manifest,
      options~,
      plan_bytes~,
      fallback~,
      staging~,
      used~,
    )
  }
  return fetch_all_concurrently(
    client,
    reference,
    manifest,
    options~,
    plan_bytes~,
    in_flight~,
    fallback~,
    staging~,
    used~,
  )
}

///|
/// 串行：一层下完再下一层，共用一个客户端（与老行为一致）。
async fn fetch_all_serially(
  client : RegistryClient,
  reference : ImageReference,
  manifest : @oci_spec.Manifest,
  options~ : PullOptions,
  plan_bytes~ : Int64,
  fallback~ : String = "",
  staging~ : String? = None,
  used~ : Ref[Bool],
) -> (PulledBlob, Array[PulledBlob]) raise RegistryError {
  // config 不是层：它不占层号，只报整体字节
  let config = fetch_blob(
    client,
    reference,
    manifest.config,
    0,
    kind=ConfigBlob,
    options~,
    staging~,
    plan_total_bytes=plan_bytes,
    fallback~,
    landed=used,
  )
  let layers : Array[PulledBlob] = []
  let mut done_bytes : Int64 = 0L
  for index, descriptor in manifest.layers {
    let blob = fetch_blob(
      client,
      reference,
      descriptor,
      index,
      kind=LayerBlob,
      options~,
      staging~,
      plan_done_bytes=done_bytes,
      plan_total_bytes=plan_bytes,
      fallback~,
      landed=used,
    )
    done_bytes = done_bytes + blob.compressed_size()
    layers.push(blob)
  }
  (config, layers)
}

///|
/// 并发：`in_flight` 层同时在途，结果按 manifest 顺序排回去。
///
/// 每一层（以及 config）都在自己的连接上跑：token 是同一个，
/// 但连接不共享——共享的 `@http.Client` 一次只服务一个请求。
///
/// 失败时不往上抛：`spawn` 里抛出去只会把同组其他层一起取消，而取消中的任务
/// 连在途名额都放不掉，收尾就成了「谁先死看运气」。这里把错误塞进数组，
/// 等所有层都停下来之后再统一报第一件出错的事。
async fn fetch_all_concurrently(
  client : RegistryClient,
  reference : ImageReference,
  manifest : @oci_spec.Manifest,
  options~ : PullOptions,
  plan_bytes~ : Int64,
  in_flight~ : Int32,
  fallback~ : String = "",
  staging~ : String? = None,
  used~ : Ref[Bool],
) -> (PulledBlob, Array[PulledBlob]) raise RegistryError {
  let gate = @semaphore.Semaphore(in_flight)
  let failures : Array[RegistryError] = []
  // 「已经下完多少」只能由调度这边记：各层自己算出来的是层内字节
  let finished_bytes : Ref[Int64] = { val: 0L, }
  let grouped = @async.with_task_group(group => {
    // config 不占在途名额：它是几十 KB 的一块，跟第一层挤在一起下最划算
    let config_task = group.spawn(() => {
      let outcome = Some(
        fetch_on_own_connection(client, reference, own => {
          fetch_blob(
            own,
            reference,
            manifest.config,
            0,
            kind=ConfigBlob,
            options~,
            staging~,
            plan_total_bytes=plan_bytes,
            fallback~,
            landed=used,
          )
        }),
      ) catch {
        err => {
          failures.push(err)
          None
        }
      }
      outcome
    })
    let tasks : Array[@async.Task[PulledBlob?]] = []
    for index, descriptor in manifest.layers {
      gate.acquire()
      tasks.push(
        group.spawn(() => {
          let outcome = Some(
            fetch_on_own_connection(client, reference, own => {
              let blob = fetch_blob(
                own,
                reference,
                descriptor,
                index,
                kind=LayerBlob,
                options~,
                staging~,
                plan_done_bytes=finished_bytes.val,
                plan_total_bytes=plan_bytes,
                fallback~,
                landed=used,
              )
              finished_bytes.val = finished_bytes.val + blob.compressed_size()
              // 层与层之间有空窗：报一次整体进度，进度行就不会定住
              match options.on_progress {
                Some(callback) =>
                  callback(
                    Progress(received=finished_bytes.val, total=plan_bytes),
                  )
                None => ()
              }
              blob
            }),
          ) catch {
            err => {
              failures.push(err)
              None
            }
          }
          gate.release()
          outcome
        }),
      )
    }
    // 按创建顺序取结果：`tasks` 的顺序就是 manifest 的顺序，层序因此不会乱
    let layers : Array[PulledBlob] = []
    for task in tasks {
      match task.wait() {
        Some(blob) => layers.push(blob)
        None => ()
      }
    }
    (config_task.wait(), layers)
  }) catch {
    err =>
      raise Network(
        "\{reference.canonical()}: pulling the layers failed: \{err.to_string()}",
      )
  }
  match failures {
    [first, ..] => raise first
    [] =>
      match grouped {
        (Some(config), layers) => (config, layers)
        // config 的失败本该被记进 `failures`；走到这里说明状态没对上，保守报一句
        (None, _) =>
          raise Network(
            "\{reference.canonical()}: the config blob was never fetched",
          )
      }
  }
}

///|
/// 在一条**专属**连接上跑一次取 blob。
///
/// `template` 只是用来抄 base 与 token：真正拨号的是这里新开的那个，
/// 用完必关（连接断了不会有人替它收 fd）。同一层要跟一次 307 到 CDN，
/// 那是 `get_following_redirects` 自己的事，与这里的「一条连接」不冲突。
async fn fetch_on_own_connection(
  template : RegistryClient,
  reference : ImageReference,
  action : async (RegistryClient) -> PulledBlob raise RegistryError,
  fallback~ : String = "",
) -> PulledBlob raise RegistryError {
  let origin = if fallback.is_empty() {
    transport_origin(
      strip_scheme(template.base),
      template.base.has_prefix("http://"),
    )
  } else {
    fallback
  }
  let own = RegistryClient::connect(
    strip_scheme(origin),
    insecure=origin.has_prefix("http://"),
    token=template.token,
  ) catch {
    err =>
      raise Network(
        "cannot open a connection to \{origin} for \{reference.canonical()}: \{err}",
      )
  }
  let blob = {
    errdefer own.close()
    action(own)
  }
  own.close()
  blob
}

///|
/// 这个 blob 是 config 还是层。
///
/// 只影响进度显示：config 通常几十 KB，把它算成「第 1 层」会让层号整体错位，
/// 而用户数层数是拿它跟 `dive --layer N` 对的。
priv enum BlobKind {
  ConfigBlob
  LayerBlob
}

///|
/// 按 descriptor 取一个 blob，并校验字节与 digest 一致。
///
/// `index` 是进度事件里的层号（config 用 0，第 i 层用 i + 1），
/// 只影响显示；读的时候一段一段读，顺手把「已经拿多少」报出去。
async fn fetch_blob(
  client : RegistryClient,
  reference : ImageReference,
  descriptor : @oci_spec.Descriptor,
  index : Int32,
  kind~ : BlobKind,
  options~ : PullOptions = PullOptions::new(),
  /// 字节落到哪个目录（`None` = 读进内存）。层大了、镜像大了，
  /// 内存不该跟体积一起涨——这是流式落盘的开关
  staging~ : String? = None,
  /// 已经下完的层加起来有多少字节（整体进度用）
  plan_done_bytes~ : Int64 = 0L,
  /// 整个镜像要下多少字节（整体进度用）
  plan_total_bytes~ : Int64 = 0L,
  /// 连接到 registry 时「已确认可用」的那个 origin（见 `pull_with_client`）
  fallback~ : String = "",
  /// 这一层的字节真落了盘就立起来（见 `RemoteImage::staging_used`）。
  /// 只有**写完并 rename 过**才立：只剩一个 `.partial` 的目录仍是空壳
  landed~ : Ref[Bool] = { val: false, },
) -> PulledBlob raise RegistryError {
  let digest = descriptor.digest
  let _ = validate_blob_digest(digest)
  let path = "/v2/\{reference.repository}/blobs/\{digest}"
  let total = descriptor.size.to_int64()
  match kind {
    // config 不是层：不报层号，免得层号整体错位（`dive --layer N` 要对得上）
    ConfigBlob => ()
    LayerBlob => notify(options, LayerStarted(index~, digest~, bytes=total))
  }
  // 边下边报进度：回调直接给读正文的那一段（config 一般几十 KB，
  // 报层号只会把行刷乱，所以它只报整体）。
  // 层内的字节数要报，**整体**字节数更要报：渲染层靠「完成层之和 + 当前层」
  // 自己推算整体进度，多层并发时必然算错，所以把事实报全，让它只做减法。
  let progress = match options.on_progress {
    Some(callback) =>
      Some((received : Int64, length : Int64?) => {
        // 有 content-length 用它：重定向到 CDN 后可能与 descriptor 报的不同
        let reported_total = match length {
          Some(length) if length > 0 => length
          _ => total
        }
        // config 不占层号（那是 `dive --layer N` 要对上的），但它的字节要算进整体
        match kind {
          ConfigBlob => ()
          LayerBlob =>
            callback(LayerProgress(index~, received~, total=reported_total))
        }
        callback(
          Progress(received=plan_done_bytes + received, total=plan_total_bytes),
        )
      })
    None => None
  }
  let written = match staging {
    Some(directory) =>
      download_to_file(
        client,
        path,
        reference,
        directory,
        digest~,
        declared=descriptor.size.to_int64(),
        options~,
        fallback~,
        progress?,
      )
    None =>
      download_to_memory(
        client,
        path,
        reference,
        digest~,
        progress?,
        on_tick?=options.on_tick,
        fallback~,
      )
  }
  // 字节数先对一遍：对不上就是截断，没必要再算 sha256（流式那边已经对过了）
  if descriptor.size > 0 && written.size != descriptor.size.to_int64() {
    raise DigestMismatch(
      "blob \{digest}: descriptor says \{descriptor.size} bytes, got \{written.size}",
    )
  }
  if written.digest != digest {
    raise DigestMismatch(
      "blob \{digest}: content hash \{written.digest} does not match",
    )
  }
  // 字节真进了 `staging`：这个目录不再是空壳，收尾时不能整棵删
  if written.path is Some(_) {
    landed.val = true
  }
  match kind {
    ConfigBlob => ()
    LayerBlob => notify(options, LayerDone(index~, bytes=written.size))
  }
  {
    media_type: descriptor.media_type,
    digest,
    data: written.data,
    size: written.size,
    path: written.path,
  }
}

///|
/// 一个 blob 落地的结果：字节在内存（`data`）或在文件（`path`），以及它的摘要。
priv struct LandedBlob {
  digest : String
  size : Int64
  data : Bytes?
  path : String?
}

///|
/// 读进内存。小 blob（config、测试里的层）走这条。
async fn download_to_memory(
  client : RegistryClient,
  path : String,
  reference : ImageReference,
  digest~ : String,
  progress? : (Int64, Int64?) -> Unit,
  on_tick? : () -> Unit noraise,
  fallback~ : String = "",
) -> LandedBlob raise RegistryError {
  let reply = get_following_redirects(
    client,
    path,
    reference,
    on_progress?=progress,
    on_tick?,
    fallback~,
  )
  if reply.status == 404 {
    raise NotFound("\{reference.canonical()}: blob \{digest} is missing")
  }
  if reply.status != 200 {
    raise Network("blob \{digest} answered \{reply.status}")
  }
  let data = reply.body
  {
    digest: @oci_spec.Digest::from_sha256(data).to_string(),
    size: data.length().to_int64(),
    data: Some(data),
    path: None,
  }
}

///|
/// 边读边写盘，中途不留整段字节。
///
/// 先写 `*.partial` 再 rename：正文是流式的，断了就只剩半截文件；
/// 而下游（OCI layout 的 blob、docker-archive 的临时层）都只认「名字对 = 内容对」，
/// 半截的东西留着比删掉更难查。
async fn download_to_file(
  client : RegistryClient,
  path : String,
  reference : ImageReference,
  directory : String,
  digest~ : String,
  declared~ : Int64,
  options~ : PullOptions,
  fallback~ : String = "",
  progress? : (Int64, Int64?) -> Unit,
) -> LandedBlob raise RegistryError {
  guard declared > 0L else {
    // 没有大小就没法预估进度，也没法对账：退回内存，让上层照旧校验 digest
    return download_to_memory(
      client,
      path,
      reference,
      digest~,
      progress?,
      on_tick?=options.on_tick,
      fallback~,
    )
  }
  let target = staged_blob_path(directory, digest)
  let partial = "\{target}.partial"
  // `tmpdir` 已经把目录建好了；这里只是兜住「调用方自己给了个目录」的情况
  @fs.mkdir(directory, recursive=true, allow_exist=true) catch {
    err => raise Io("\{directory}: \{err}")
  }
  // 连不上 / 读到一半断了：临时文件不该留在 staging 目录里
  errdefer remove_quietly(partial)
  let reply = get_stream_following_redirects(
    client,
    path,
    reference,
    partial,
    progress?,
    on_tick?=options.on_tick,
    fallback~,
  )
  if reply.received != declared {
    remove_quietly(partial)
    raise DigestMismatch(
      "blob \{digest}: content-length says \{declared} bytes, got \{reply.received}",
    )
  }
  @fs.rename(partial, target, replace=true) catch {
    err => raise Io("\{target}: \{err}")
  }
  {
    digest: reply.digest,
    size: reply.received,
    data: None,
    path: Some(target),
  }
}

///|
/// 删文件，删不掉就算了：这里已经在报错的路上，再抛一个只会盖住真正的原因。
async fn remove_quietly(path : String) -> Unit noraise {
  try @fs.remove(path) catch {
    _ => ()
  } noraise {
    _ => ()
  }
}

///|
/// staging 目录里一个 blob 的文件名。用 digest 的 hex 当名字：不同层不会撞，
/// 出事时一眼能看出这半个文件是谁的。
fn staged_blob_path(
  directory : String,
  digest : String,
) -> String raise RegistryError {
  "\{directory}/\{staged_blob_name(digest)}"
}

///|
/// manifest 里的 digest 是外部输入，必须先按 OCI 规范校验再拿去拼路径/URL。
/// 否则 `sha256:../../foo` 会让 blob 写到 staging 目录之外。
fn validate_blob_digest(
  digest : String,
) -> @oci_spec.Digest raise RegistryError {
  @oci_spec.Digest::parse(digest) catch {
    err => raise Unsupported("invalid digest in descriptor: \{err}")
  }
}

///|
/// 同一个 blob 的文件名（不含目录）：`层` / `配置` —— 就是「它是什么」，
/// 而不是「它叫什么」。下游拿到的是别人的临时目录，文件名若与内容无关，
/// 那就只剩「从目录里随便捡一个 blob」（issue #138）这一条脏路可走。
fn staged_blob_name(digest : String) -> String raise RegistryError {
  let parsed = validate_blob_digest(digest)
  "\{parsed.encoded}.blob"
}

///|
/// 把 blob 的文件名换成「它是什么」（`cfg.blob` / `layer-N.blob`），
/// 调用方要的是**语义化**的名字，而不是一串 sha256。
///
/// 改名是为了让人读得懂一个临时目录：`5b2d…blob` 一堆摆在那里，
/// 分析失败时没人知道该去看哪一个。digest 本身一个字节也不丢——它还在
/// `PulledBlob` 上，校验收到的字节时用的是它。
async fn rename_staged_blob(
  blob : PulledBlob,
  target : String,
) -> Unit raise RegistryError {
  let source = match blob.path {
    Some(path) => path
    None => return
  }
  if source == target {
    return
  }
  @fs.rename(source, target, replace=true) catch {
    err => raise Io("\{target}: \{err}")
  }
  blob.path = Some(target)
}

///|
/// 与 `get_following_redirects` 同构，但正文边读边写盘。
///
/// 状态判定必须在**开写之前**：先拿头，判 307 / 404 / 200，再决定要不要写。
/// 现在的内存版是「拿到整块应答再判 307」，顺序反过来了——流式没有这个余地，
/// 开了写就没有「退回内存重试」这一说。
async fn get_stream_following_redirects(
  client : RegistryClient,
  path : String,
  reference : ImageReference,
  destination : String,
  progress? : (Int64, Int64?) -> Unit,
  on_tick? : () -> Unit noraise,
  fallback~ : String = "",
) -> StreamedBody raise RegistryError {
  // 连接本身也是「可能建不起来」的东西：`client` 的协议是调用方给的，
  // 真实能走通的那个在 `fallback` 里（见 `pull_with_client`）。
  // 只在这个函数的最外层判一次：`follow_stream` 里递归用的是**已经连上**的客户端，
  // 它们不再需要（也不该）重新定协议。
  //
  // 换协议那条（`fallback` 是明文、`client` 是 https）走的是「拿头 → 判 401 →
  // 换票 → 重头再来」这一整套，所以它直接进 `follow_stream`。
  guard !fallback.is_empty() &&
    fallback.has_prefix("http://") &&
    !client.base.has_prefix("http://") else {
    return stream_with_retry(
      client,
      path,
      reference,
      destination,
      progress?,
      on_tick?,
      fallback~,
    )
  }
  // 这里先把头拿了：`fallback` 与 `client` 协议不同时，「连不上」多半是
  // 协议不对，换一条同协议的连接没有意义——那条路由 `follow_stream`
  // 里的 `connect_origin(fallback)` 兜。
  let head = client.get_head(path) catch {
    err => {
      if !private_failure(err) {
        raise err
      }
      let retried = reconnect(client) catch { _ => raise err }
      let streamed = {
        errdefer retried.close()
        follow_stream(
          retried,
          path,
          reference,
          destination,
          progress?,
          on_tick?,
          fallback~,
        )
      }
      retried.close()
      return streamed
    }
  }
  follow_stream(
    client,
    path,
    reference,
    destination,
    progress?,
    on_tick?,
    fallback~,
    head~,
  )
}

///|
/// 拉一次正文；连接在半路上被对端收掉了就换一条重来（只重来一次）。
///
/// 空闲连接被收掉在真实 registry 上很常见：拿头是一次请求，换票（Docker Hub 的
/// `auth.docker.io`）是另一次跨主机往返，回来的那条连接常常已经死了。撞上它时
/// 报出来的是 `ConnectionClosed`——一句话把「连接被收了」说成「TLS 握手失败」，
/// 与证书坏了长得一模一样（issue #153 的现场）。
///
/// 重来一次是安全的：`Network` / `Io` 意味着这一遍**一个字节都没打算留下**
/// （写盘走的是 `.partial` + rename）；只重来一次，所以一个真的坏掉的 registry
/// 不会把我们拖进无限重连。
async fn stream_with_retry(
  client : RegistryClient,
  path : String,
  reference : ImageReference,
  destination : String,
  progress? : (Int64, Int64?) -> Unit,
  on_tick? : () -> Unit noraise,
  fallback~ : String = "",
) -> StreamedBody raise RegistryError {
  follow_stream(
    client,
    path,
    reference,
    destination,
    progress?,
    on_tick?,
    fallback~,
  ) catch {
    err => {
      if !private_failure(err) {
        raise err
      }
      let fresh = reconnect(client) catch { _ => raise err }
      let streamed = {
        errdefer fresh.close()
        follow_stream(
          fresh,
          path,
          reference,
          destination,
          progress?,
          on_tick?,
          fallback~,
        )
      }
      fresh.close()
      streamed
    }
  }
}

///|
/// 单个 blob 允许跟随的重定向次数上限。CDN 偶尔会跳两三次，
/// 但恶意 registry 用 `Location` 指回自己会让递归永不终止，
/// 每次还新建一条连接，最终耗尽 fd 与栈。
let max_blob_redirects : Int32 = 8

///|
/// `get_stream_following_redirects` 的本体：已经拿到头（或自己拿一次），
/// 之后按状态码分支。
///
/// `fallback` 只往下传：换票（`fetch_token`）与再跳一次（`connect_origin`）
/// 都要用它，而它们的目标 host 与这里的 `client` 不一定相同。
async fn follow_stream(
  client : RegistryClient,
  path : String,
  reference : ImageReference,
  destination : String,
  progress? : (Int64, Int64?) -> Unit,
  on_tick? : () -> Unit noraise,
  fallback~ : String = "",
  hops~ : Int32 = 0,
  head? : HttpStreamReply,
) -> StreamedBody raise RegistryError {
  let head = match head {
    Some(head) => head
    None => client.get_head(path)
  }
  if head.status == 401 && !client.has_token() {
    // 换票必须发生在**开写之前**：一旦往盘上写了一半，
    // 就没有「换个 token 重来」的余地了
    let challenge_text = head.header("www-authenticate").unwrap_or("")
    let challenge = match parse_challenge(challenge_text) {
      Some(challenge) => challenge
      None =>
        raise Auth(
          "\{reference.canonical()}: 401 without a usable WWW-Authenticate header (\{challenge_text})",
        )
    }
    client.skip_body()
    client.set_token(fetch_token(client, challenge, reference, fallback~))
    return follow_stream(
      client,
      path,
      reference,
      destination,
      progress?,
      on_tick?,
      fallback~,
    )
  }
  if head.is_redirect() {
    if hops >= max_blob_redirects {
      client.skip_body()
      raise Network(
        "blob \{path} redirected more than \{max_blob_redirects} times",
      )
    }
    let location = head.header("location").unwrap_or("")
    if location.is_empty() {
      raise Network(
        "blob \{path} answered \{head.status} without a Location header",
      )
    }
    // 这条应答的正文不会再读了：丢掉它，连接才能接着用
    client.skip_body()
    let (origin, target) = resolve_location(client.base, location)
    // 目标可能是对方嘴里的 https，而真正能走通的是明文：`connect_origin` 负责这一跳
    let mirror = connect_origin(origin, fallback~)
    // 重定向的目标可能是几百 MB 的层：正文在这条连接上边读边写。
    // CDN 那边还可能再跳一次（S3、CloudFront 都会），所以这里先拿头再判。
    // 中间那条连接**没有**交给 `errdefer`：`mirror.close()` 必须在 return 之前
    // 真的执行到，否则每跳一次泄漏一条连接。
    errdefer mirror.close()
    let streamed = follow_stream(
      mirror,
      target,
      reference,
      destination,
      progress?,
      on_tick?,
      fallback~,
      hops=hops + 1,
    )
    mirror.close()
    return streamed
  }
  if head.status == 404 {
    client.skip_body()
    raise NotFound("\{reference.canonical()}: blob \{path} is missing")
  }
  if head.status != 200 {
    client.skip_body()
    raise Network("blob \{path} answered \{head.status}")
  }
  // 200：正文接着在这条连接上读，不跳过。
  //
  // 读正文这一下也可能撞上一条**已经死了的空闲连接**：拿头是一次请求，
  // 换票（Docker Hub 的 `auth.docker.io`）又是另一次跨主机往返，等回来时
  // 这条连接早被对端收掉了——报出来的是一句 `ConnectionClosed`，
  // 与证书坏了长得一模一样。第一次一个字节都没读到（`reading the response
  // body` 之后才失败、`received = 0`），所以整段重来是安全的。
  stream_body(client, path, destination, progress?, on_tick?)
}

///|
/// 把这一条应答的正文写进 `destination`（先写 `.partial`，调用方负责 rename）。
async fn stream_body(
  client : RegistryClient,
  path : String,
  destination : String,
  progress? : (Int64, Int64?) -> Unit,
  on_tick? : () -> Unit noraise,
) -> StreamedBody raise RegistryError {
  let file = @fs.create(destination) catch {
    err => raise Io("\{destination}: \{err}")
  }
  let sink : &@io.Writer = file
  errdefer file.close()
  let streamed = client.read_stream(sink, on_progress?=progress, on_tick?)
  file.close()
  ignore(path)
  streamed
}

///|
/// blob 端点专用：307 到 CDN 时跟过去，但**不带** `Authorization`。
///
/// 分发凭据不该跟着重定向跑到 CDN 上（真实世界里那个 URL 是签名过的，
/// 再加一个 registry token 只会让对方困惑）；blob 本身是公开可读的字节。
async fn get_following_redirects(
  client : RegistryClient,
  path : String,
  reference : ImageReference,
  on_progress? : (Int64, Int64?) -> Unit,
  on_tick? : () -> Unit noraise,
  fallback~ : String = "",
  hops~ : Int32 = 0,
) -> HttpReply raise RegistryError {
  let reply = follow_authorized(client, path, reference, fallback~)
  if !reply.is_redirect() {
    return reply
  }
  if hops >= max_blob_redirects {
    raise Network(
      "blob \{path} redirected more than \{max_blob_redirects} times",
    )
  }
  let message = reply.header("location").unwrap_or("")
  if message.is_empty() {
    raise Network(
      "blob \{path} answered \{reply.status} without a Location header",
    )
  }
  let (origin, target) = resolve_location(client.base, message)
  let mirror = connect_origin(origin, fallback~)
  // CDN 可能再跳一次（S3/CloudFront）：在同一条新连接上递归跟完。
  let followed = {
    errdefer mirror.close()
    get_following_redirects(
      mirror,
      target,
      reference,
      on_progress?,
      on_tick?,
      fallback~,
      hops=hops + 1,
    )
  }
  mirror.close()
  followed
}

///|
/// `get_authorized` 的外壳：连接本身建不起来时按 `fallback` 的协议再试一次。
///
/// 为什么要这一层：`RegistryClient::connect` **不拨号**，失败发生在第一次 GET。
/// 而第一次 GET 恰好是 manifest——它要过 401 → 换票那道门。换票那条连接
/// 已经有 `fetch_token` 自己的兜底，这里补的是「manifest 那一跳」：
/// Docker Hub 的 API 端点（`registry-1.docker.io`）在只装了弱 CA 包的环境里
/// 建不起 TLS 连接，明文 80 却是通的。
///
/// 只在「模棱两可的失败」上重试（见 `private_failure`）：401 / 404 是对方的准话，
/// 换个协议再问一遍只会把同一个错误拖成两倍耗时。
async fn follow_authorized(
  client : RegistryClient,
  path : String,
  reference : ImageReference,
  fallback~ : String = "",
) -> HttpReply raise RegistryError {
  guard !fallback.is_empty() &&
    fallback.has_prefix("http://") &&
    !client.base.has_prefix("http://") else {
    return get_authorized(client, path, "", reference, fallback~)
  }
  get_authorized(client, path, "", reference, fallback~) catch {
    err => {
      if !private_failure(err) {
        raise err
      }
      let retried = connect_origin(fallback, fallback~) catch { _ => raise err }
      let reply = {
        errdefer retried.close()
        get_authorized(retried, path, "", reference, fallback~)
      }
      retried.close()
      reply
    }
  }
}

///|
/// 只重放一次。要 token 的 registry 第一次就明说了；第二次还 401
/// 就说明凭据不对，再试只是把错误拖成超时。
///
/// `fallback` 是「换票时那条连接该落在哪」的兜底判据（见 `transport_origin`）：
/// 只给授权的调用方传，取 blob 的那几条不给——它们只在这个函数里判 401，
/// 而 401 时还没有重定向，用不上。
async fn get_authorized(
  client : RegistryClient,
  path : String,
  accept : String,
  reference : ImageReference,
  fallback~ : String = "",
) -> HttpReply raise RegistryError {
  let headers : Map[String, String] = Map([])
  if !accept.is_empty() {
    headers.set("accept", accept)
  }
  let reply = client.get(path, headers~)
  if reply.status != 401 || client.has_token() {
    if reply.status == 401 {
      raise Auth(
        "\{reference.canonical()}: the registry rejected the token (401 on \{path})",
      )
    }
    return reply
  }
  let challenge_text = reply.header("www-authenticate").unwrap_or("")
  let challenge = match parse_challenge(challenge_text) {
    Some(challenge) => challenge
    None =>
      raise Auth(
        "\{reference.canonical()}: 401 without a usable WWW-Authenticate header (\{challenge_text})",
      )
  }
  if challenge.scheme != "bearer" {
    raise Auth(
      "\{reference.canonical()}: the registry asks for Basic auth, which needs a password; pass a token instead",
    )
  }
  let token = fetch_token(client, challenge, reference, fallback~)
  client.set_token(token)
  let retry = retry_with_token(client, path, headers, fallback~)
  if retry.status == 401 || retry.status == 403 {
    raise Auth(
      "\{reference.canonical()}: the token was rejected (\{retry.status} on \{path})",
    )
  }
  retry
}

///|
/// 带上 token 重发那一次请求；原来那条连接断了就换一条再说一遍。
///
/// 为什么要这一步：拿 token 是一次**跨主机的往返**（Docker Hub 上是另一个域名
/// `auth.docker.io`），中间隔着几十毫秒级的等待。registry 那条空闲连接在这段
/// 时间里被对端关掉很常见——实测在 CNB 上必现：
///
/// ```text
/// layer 1 done: 2.4 KiB (total 100%)
/// registry error: cannot open a TLS connection to registry-1.docker.io:
///   ConnectionClosed; the CA bundle in use is /etc/ssl/certs/ca-certificates.crt
/// ```
///
/// 报的是「TLS 建不起来」，看起来像证书问题，其实 token 已经换到了，
/// 只是拿它去请求时复用了那条**已经死掉**的连接。所以这里退到一条新连接上
/// 再请求一次——第一次请求本身就没拿到答复（`Network` / `Io`），重放是安全的。
async fn retry_with_token(
  client : RegistryClient,
  path : String,
  headers : Map[String, String],
  fallback~ : String = "",
) -> HttpReply raise RegistryError {
  let first = client.get(path, headers~) catch {
    err => {
      if !private_failure(err) {
        raise err
      }
      // 新连接走哪条协议：`client` 自己那条已经证明收发都不通了，
      // 所以按 `fallback` 重新定；`fallback` 为空时原样沿用 `client` 的协议
      let fresh = try {
        if fallback.is_empty() {
          reconnect(client)
        } else {
          connect_origin(fallback, fallback~)
        }
      } catch {
        _ => raise err
      }
      let replied = {
        errdefer fresh.close()
        match client.token {
          Some(token) => fresh.set_token(token)
          None => ()
        }
        fresh.get(path, headers~)
      }
      fresh.close()
      replied
    }
  }
  first
}

///|
/// 照抄一个客户端的协议与 token 重新建一条连接（`connect_origin` 只认 origin，
/// 这里手上只有 `client.base`）。
async fn reconnect(
  client : RegistryClient,
) -> RegistryClient raise RegistryError {
  let plain = client.base.has_prefix("http://")
  let host = strip_scheme(client.base)
  RegistryClient::connect(host, insecure=plain, token=client.token) catch {
    err => raise Network("cannot open a connection to \{client.base}: \{err}")
  }
}

///|
/// 查询参数值转义：保留 unreserved 字符与 `:` `/`，其余字节做百分号编码。
/// 不用 core 的 `percent::encode`，它会把 `:` 也转义，破坏 OCI scope 语法。
fn encode_query_value(text : String) -> String {
  let builder = StringBuilder()
  let hex = [
    '0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F',
  ]
  for ch in text {
    let code = ch.to_int()
    if (code >= 'a'.to_int() && code <= 'z'.to_int()) ||
      (code >= 'A'.to_int() && code <= 'Z'.to_int()) ||
      (code >= '0'.to_int() && code <= '9'.to_int()) ||
      code == '-'.to_int() ||
      code == '_'.to_int() ||
      code == '.'.to_int() ||
      code == '~'.to_int() ||
      code == ':'.to_int() ||
      code == '/'.to_int() {
      builder.write_char(ch)
    } else if code < 0x80 {
      builder.write_string("%")
      builder.write_char(hex[code / 16])
      builder.write_char(hex[code % 16])
    } else {
      // 非 ASCII：按 UTF-8 字节编码。这里用 strconv 的 UTF-8 编码入口。
      let bytes = @encoding.encode(UTF8, ch.to_string())
      for byte in bytes {
        builder.write_string("%")
        builder.write_char(hex[byte.to_int() / 16])
        builder.write_char(hex[byte.to_int() % 16])
      }
    }
  }
  builder.to_string()
}

///|
/// 拿挑战去换 token。
///
/// `realm` 是完整 URL，可能是另一个域名（Docker Hub 就是 auth.docker.io），
/// 所以这里单开一个只连 realm 的客户端，不复用 registry 那一个。
async fn fetch_token(
  client : RegistryClient,
  challenge : AuthChallenge,
  reference : ImageReference,
  fallback~ : String = "",
) -> String raise RegistryError {
  ignore(client)
  if challenge.realm.is_empty() {
    raise Auth("\{reference.canonical()}: Bearer challenge has no realm")
  }
  let (origin, path) = split_url(challenge.realm)
  let scope = if challenge.scope.is_empty() {
    "repository:\{reference.repository}:pull"
  } else {
    challenge.scope
  }
  // service / scope 来自 registry 的 WWW-Authenticate，是外部输入。
  // `&` / `#` 等字符原样拼进查询串会注入或截断参数；按 RFC 3986 转义，
  // 但保留 `:` `/`（OCI scope 如 `repository:a/b:pull` 需要它们）。
  let query = if challenge.service.is_empty() {
    "\{path}?scope=\{encode_query_value(scope)}"
  } else {
    "\{path}?service=\{encode_query_value(challenge.service)}&scope=\{encode_query_value(scope)}"
  }
  // origin 现在带协议（重定向需要），`connect` 只吃 host
  // 挑战里的 `https://` 只是默认写法：连不上就按已知能走的明文再试一次
  let token_client = connect_for_token(origin, fallback)
  // 换票失败也要关掉这条连接：它连的是 auth 服务，与 registry 不是同一个对象。
  // `errdefer` 只在抛错时触发，正常路径下面手动 close——两条路都得关。
  let reply = {
    errdefer token_client.close()
    token_client.get(query)
  }
  token_client.close()
  if reply.status != 200 {
    raise Auth(
      "\{reference.canonical()}: token endpoint answered \{reply.status}",
    )
  }
  // 换票应答也是正文：`get` 只收头，body 得自己读
  let body = reply.body
  let text = utf8(body)
  let json = @json.parse(text) catch {
    err => raise Auth("token endpoint returned non-JSON: \{err.to_string()}")
  }
  match json {
    Object(fields) =>
      match fields.get("token") {
        Some(String(token)) => token
        _ =>
          match fields.get("access_token") {
            Some(String(token)) => token
            _ =>
              raise Auth(
                "token endpoint returned neither token nor access_token",
              )
          }
      }
    _ => raise Auth("token endpoint returned a non-object")
  }
}

///|
/// 「这个 https origin 值得退回 `fallback` 的明文再试一次吗」。
///
/// 两个前提缺一不可：对方给的是 https，而我们知道某个明文 origin 能走通。
/// 空 `fallback` 一律不算——没有依据的重试只会把错误拖成两倍耗时。
fn String::needs_plaintext_retry(self : String, fallback : String) -> Bool {
  self.has_prefix("https://") && fallback.has_prefix("http://")
}

///|
/// 第一次连这个 registry 时该怎么定「协议」。
///
/// `insecure` 是用户**明确**说过的：`--insecure-registry` 就是明文 http，
/// 直接照办，一次错都不试。
fn transport_origin(host : String, insecure : Bool) -> String {
  if insecure {
    "http://\{host}"
  } else {
    "https://\{host}"
  }
}

///|
/// 连一个「已经知道协议」的 origin（`https://host` / `http://host`）。
///
/// 换票那条路（`fetch_token`）与重定向那条路都用它：前者拿到的 realm 本身就是
/// 完整 URL，后者拿到的 Location 也是。
async fn connect_origin(
  origin : String,
  fallback~ : String = "",
  label~ : String = "",
) -> RegistryClient raise RegistryError {
  // `label` 只用来把话说清楚：同一个 `Network` 到底是「registry 连不上」
  // 还是「换票端点连不上」，只有调用方知道
  let place = if label.is_empty() { "" } else { " for \{label}" }
  RegistryClient::connect(
    strip_scheme(origin),
    insecure=origin.has_prefix("http://") ||
      origin.needs_plaintext_retry(fallback),
  ) catch {
    err => {
      // 挑战 / 重定向给的 origin 只是「对方这么说」：它常把 https 写在前面，
      // 而真正能走通的是明文。连不上就按已知的协议再试一次——
      // `fallback` 为空时没有依据，原样把错误交出去。
      if origin.needs_plaintext_retry(fallback) {
        return connect_origin(fallback, fallback~, label~)
      }
      // `err` 里已经带了「哪台 host、用的是什么信任根」，别再包一层
      raise Network("\{err}\{place}")
    }
  }
}

///|
/// 换票端点：挑战里的 realm 优先，连不上就退回 `fallback` 的协议。
///
/// 为什么需要兜底：Docker Hub 的 realm 是另一个域名（`auth.docker.io`），
/// 而 `RegistryClient::connect` 拿 `SystemRoot` 当信任根。上游的 CI 镜像
/// （CNB 那份）里 CA 包一读就报 `errors while performing read`，于是
/// 「连 registry 好得很、换票这一步却建不起 TLS」——报错只剩一句
/// 「token endpoint 连不上」，看起来像网络问题。
/// 挑战把 `https://` 写在前面只是默认写法，并不等于明文不通，所以退回明文
/// 是**只对换票端点**的兜底；registry 自己的协议由 `pull_image` 定。
async fn connect_for_token(
  origin : String,
  fallback : String,
) -> RegistryClient raise RegistryError {
  // 没有「已知能走通的明文 origin」时不自动降级：挑战里的 https realm
  // 必须走 TLS。只有调用方明确知道注册中心是明文（insecure / 测试里的
  // 假 registry）才可能把 http fallback 传进来。
  connect_origin(origin, fallback~, label="the token endpoint")
}

///|
/// 这个失败像不像「这条路走不通」（而不是「对方明确拒绝了」）。
///
/// 只有这种模棱两可的失败才值得换协议再试一次：401 / 404 / digest 不符
/// 都是对方给了准话，换明文只会把错误再拿一遍。
fn private_failure(err : RegistryError) -> Bool {
  match err {
    Network(_) | Io(_) => true
    _ => false
  }
}

///|
/// `https://host/path` 拆成 `(协议 + host, path)`；只吃 http(s) 两种协议。
///
/// 返回的 origin 带协议：`RegistryClient::connect` 用它决定走不走 TLS，
/// 而重定向目标可能从 `https` 掉到 `http`（自建 registry），协议不能丢。
fn split_url(url : String) -> (String, String) raise RegistryError {
  let (scheme, rest) = if url.has_prefix("https://") {
    ("https://", url[8:].to_owned())
  } else if url.has_prefix("http://") {
    ("http://", url[7:].to_owned())
  } else {
    raise Auth("not an http(s) URL: \{url}")
  }
  match rest.find("/") {
    None => ("\{scheme}\{rest}", "/")
    Some(index) => ("\{scheme}\{rest[:index]}", rest[index:].to_owned())
  }
}

///|
/// manifest 端点要声明的类型：index 与 manifest 都列上，
/// 否则 registry 会挑一个它觉得好的（老版本会给你 schema 1 的 manifest）。
fn manifest_accept_header() -> String {
  [
    @oci_spec.oci_index_media_type, @oci_spec.docker_manifest_list_media_type, @oci_spec.oci_manifest_media_type,
    @oci_spec.docker_manifest_media_type,
  ].join(", ")
}

///|
fn utf8(data : Bytes) -> String {
  @encoding.decoder(UTF8).decode_lossy(data)
}

///|
fn notify(options : PullOptions, event : PullEvent) -> Unit {
  match options.on_progress {
    Some(callback) => callback(event)
    None => ()
  }
}

///|
/// 默认目标平台：`linux` + 当前编译架构。
///
/// 镜像分析场景里 `linux` 是几乎唯一的答案（容器就长在 linux 上），
/// 所以 os 写死；arch 跟着编译目标走，交叉分析时用 `--platform` 显式改。
pub fn host_platform() -> @oci_spec.Platform {
  {
    architecture: host_architecture(),
    os: "linux",
    os_version: None,
    os_features: None,
    variant: None,
  }
}

///|
/// 当前编译架构的 registry 叫法。
///
/// 没有现成的运行时探测（MoonBit 的 `@env` 只给环境变量），
/// 所以走编译期分支：native 后端在 x86_64 与 aarch64 上最多，
/// 其余架构留一个环境变量口子，别硬猜。
fn host_architecture() -> String {
  match @env.get_env_var("DIVE_PLATFORM_ARCH") {
    Some(arch) => arch
    None => default_architecture()
  }
}

///|
fn default_architecture() -> String {
  target_architecture()
}

///|
/// 去掉 `https://` / `http://` 前缀：`RegistryClient::connect` 只吃 host。
fn strip_scheme(origin : String) -> String {
  if origin.has_prefix("https://") {
    origin[8:].to_owned()
  } else if origin.has_prefix("http://") {
    origin[7:].to_owned()
  } else {
    origin
  }
}

///|
/// 在指定目录下开一个这次拉取专用的临时目录，返回它的路径。
///
/// 为什么要给落点：默认的 `@fs.tmpdir` 把事情摊在 `/tmp` 根下，
/// 一次拉取就留下一个 `dive-blobs-*` / `dive-registry-*` 目录。
/// 用户既不知道该去 `/tmp` 里找，也认不出那一堆随机后缀是干什么的——
/// issue #133 里看到的「几个文件夹都是空的」就是它们。
///
/// 给了 `parent` 就落在 `parent` 里一层：`{parent}/{prefix}*` 只有一个目录，
/// 镜像的全部中间产物（压缩 blob、`--save` 的归档）都在它里面。
pub async fn make_staging_dir(
  parent~ : String? = None,
  prefix~ : String = "dive-",
) -> String raise RegistryError {
  match parent {
    Some(parent) => {
      @fs.mkdir(parent, recursive=true, allow_exist=true) catch {
        err => raise Io("cannot create \{parent}: \{err}")
      }
      let path = "\{parent}/\{prefix}\{unique_suffix()}"
      @fs.mkdir(path, permission=0o700) catch {
        err => raise Io("cannot create \{path}: \{err}")
      }
      path
    }
    None =>
      @fs.tmpdir(prefix~) catch {
        err => raise Io("cannot create a temporary directory: \{err}")
      }
  }
}

///|
/// 一个够用的唯一后缀：单调时钟的纳秒值（每毫秒递增，撞不到前一次的目录）。
///
/// `@fs.tmpdir` 那套（`dive-foo.893.9d53d17c`）只能用在系统临时目录下；
/// 这里要落在用户给的父目录里，得自己起名。
fn unique_suffix() -> String {
  @async.now().to_string()
}

///|
/// 测试入口：给定 realm 与调用方提供的 fallback，换票端点实际用哪条协议。
pub fn token_origin_is_insecure_for_test(
  origin : String,
  fallback : String,
) -> Bool {
  origin.has_prefix("http://") || origin.needs_plaintext_retry(fallback)
}

///|
/// 测试入口：暴露重定向上限，钉住它不是无限大。
pub fn max_blob_redirects_for_test() -> Int32 {
  max_blob_redirects
}

///|
/// 测试入口：暴露查询参数转义，钉住 `&`/`#` 与 OCI scope 的行为。
pub fn encode_query_value_for_test(text : String) -> String {
  encode_query_value(text)
}
