import { createSignal, For } from 'solid-js';
import cn from 'clsx';

import { SettingRow } from 'panel/common/ui/SettingRow';
import theme from 'panel/lib/theme';

import s from './Privacy.module.pcss';

/**
 * 隐私页。
 *
 * 语义就一句话：一个开关 = 一个键 = 一次单键提交。
 *
 *   前端只发 `key=0|1`，不做整表回写，也不做前端排队；
 *   后端用进程级锁包住 read-modify-write + apply，并发请求天然串行；
 *   值没变就不落盘、不重建规则（内容签名幂等）。
 *
 * 旧版的「连着点只有第一个真」有两个来源：
 *   1) 后端按「本次改了 2 个以上键」判定前端整表回写并整表退回 —— 前端本来就是
 *      整表回写，所以第二个开关起必然被吞；
 *   2) 前端整表并发提交时，两个 CGI 进程各自 load_conf → 改键 → save_conf，
 *      后写的覆盖前写的（丢失更新）。
 * 现在这两条都从结构上消失：单键提交不需要「猜意图」，进程锁消除并发覆盖。
 *
 * 首帧仍是同步 XHR 取初值：signal 出生即真值，没有第二帧可跳。
 */

const ENDPOINT = 'http://127.0.0.1:6081/cgi-bin/privacy';

const KEYS = ['dns', 'vpn', 'ip', 'ntp', 'dhcp', 'smb', 'tcp', 'snmp', 'fuzz', 'reach'] as const;

type PrivacyKey = (typeof KEYS)[number];
type PrivacyState = Record<PrivacyKey, boolean>;

type Item = { key: PrivacyKey; title: string; desc: string };

const ITEMS: Item[] = [
    {
        key: 'dns',
        title: '防止 DNS 泄露',
        desc: '丢弃 mDNS / SSDP / NetBIOS 探针（raw 表前置拦截，早于 REDIRECT），解析强制走 AGH 加密上游。',
    },
    {
        key: 'vpn',
        title: '防止 VPN 泄露',
        desc: '阻断 STUN / TURN 与 Teredo 隧道协商，WebRTC 暴露不出真实出口；VPN 断开也不会回落到本地网络。',
    },
    {
        key: 'ip',
        title: '防止 IP 泄露',
        desc: '屏蔽 WebRTC ICE 收集所需的 STUN 端口，网站拿不到局域网 IP 与公网映射地址。',
    },
    {
        key: 'ntp',
        title: '防止 NTP 时钟泄露',
        desc: '丢弃出网 NTP 对时请求（UDP 123）。时钟偏差可跨网络关联同一设备；本机时间由系统维护不受影响。',
    },
    {
        key: 'dhcp',
        title: '防止 DHCP 探测泄露',
        desc: '丢弃出网 DHCP 广播（UDP 67）。防恶意热点通过 DHCP 指纹识别设备型号与系统。',
    },
    {
        key: 'smb',
        title: '防止局域网探测泄露',
        desc: '丢弃 NetBIOS / SMB 出网流量（137/139/445）。防内网扫描器读取设备名与共享目录。',
    },
    {
        key: 'tcp',
        title: '防止明文协议泄露',
        desc: '丢弃 Telnet / SMTP / POP3 / IMAP 明文端口出网（23/25/110/143）。防 App 明文回传数据。',
    },
    {
        key: 'snmp',
        title: '防止 SNMP 信息泄露',
        desc: '丢弃 SNMP 查询与陷阱（161/162）。防设备信息（系统版本、接口列表）被读取。',
    },
    {
        key: 'fuzz',
        title: '模糊 IP 地址',
        desc: '屏蔽 ICMP 时间戳与地址掩码回应；IPv6 隐私扩展与 TTL 归一化按内核能力启用，实际结果写入 privacy_post.log。',
    },
    {
        key: 'reach',
        title: '直连可达',
        desc: '把被投毒的域名钉到实测可连的真实 IP（只改解析结果，出口不变、不走代理）。开启后 github 等站点直接可开；域名到 IP 的对照表在 /data/adb/agh/reach.map，可自行增减。',
    },
];

const CHECKS = [
    { label: 'DNS 泄露检测', url: 'https://browserleaks.com/dns' },
    { label: 'WebRTC 泄露检测', url: 'https://browserleaks.com/webrtc' },
    { label: 'IP 与位置检测', url: 'https://ipleak.net/' },
    { label: '综合检测', url: 'https://browserleaks.com/ip' },
];

/** 读不到 conf 时的兜底：网络层八项全开，模糊 IP / 直连可达默认关（都改系统侧，不该默认执行）。 */
const defaults = (): PrivacyState =>
    KEYS.reduce((acc, k) => {
        acc[k] = k !== 'fuzz' && k !== 'reach';

        return acc;
    }, {} as PrivacyState);

const toBool = (v: unknown): boolean | undefined => {
    if (typeof v === 'boolean') return v;
    if (typeof v === 'number') return v !== 0;
    if (typeof v === 'string') return v !== '0' && v !== '' && v !== 'false';

    return undefined;
};

/** 同步读取 conf，在组件构造期调用一次。 */
const readState = (): PrivacyState => {
    const state = defaults();

    try {
        const xhr = new XMLHttpRequest();

        xhr.open('GET', ENDPOINT, false);
        xhr.send();

        if (xhr.status !== 200) {
            return state;
        }

        const data = JSON.parse(xhr.responseText || '{}') as Record<string, unknown>;

        for (const k of KEYS) {
            const b = toBool(data[k]);

            if (typeof b === 'boolean') {
                state[k] = b;
            }
        }
    } catch {
        // 读不到就维持兜底值。
    }

    return state;
};

export const Privacy = () => {
    // 构造期同步求值：初值即真值，没有第二帧可跳。
    const [state, setState] = createSignal<PrivacyState>(readState());

    /**
     * 一个开关 = 一次单键提交。
     *
     * 只发 `key=0|1`，不做整表回写：服务端从磁盘现值出发只覆盖这一个键，
     * 并发请求由 CGI 的进程锁串行化，不会互相覆盖。
     * 返回体只用来回校这一个键，没落盘就把 UI 纠正回真值。
     */
    const push = (key: PrivacyKey, checked: boolean): void => {
        try {
            const xhr = new XMLHttpRequest();

            xhr.open('POST', ENDPOINT, true);
            xhr.setRequestHeader('Content-Type', 'text/plain');
            xhr.onloadend = () => {
                try {
                    const data = JSON.parse(xhr.responseText || '{}') as Record<string, unknown>;
                    const b = toBool(data[key]);

                    if (typeof b === 'boolean' && b !== state()[key]) {
                        setState({ ...state(), [key]: b });
                    }
                } catch {
                    // 返回体异常就保留本地状态。
                }
            };
            xhr.send(`${key}=${checked ? 1 : 0}`);
        } catch {
            // 发送失败：把这一个开关退回原值。
            setState({ ...state(), [key]: !checked });
        }
    };

    const toggle = (key: PrivacyKey, checked: boolean): void => {
        setState({ ...state(), [key]: checked });
        push(key, checked);
    };

    return (
        <div class={cn(theme.layout.container, s.container)}>
            <div class={cn(theme.layout.containerIn, theme.layout.containerIn_one_col)}>
                <h1 class={cn(theme.layout.title, theme.title.h4, theme.title.h3_tablet, s.title)}>
                    隐私
                </h1>

                <div id="privacy-leaks">
                    <For each={ITEMS}>
                        {(item) => (
                            <SettingRow
                                variant="switch"
                                id={`privacy_${item.key}`}
                                title={item.title}
                                description={item.desc}
                                align="top"
                                checked={state()[item.key]}
                                onChange={(checked: boolean) => toggle(item.key, checked)}
                            />
                        )}
                    </For>
                </div>

                <div class={s.checks} id="privacy-checks">
                    <div class={s.checksTitle}>泄露检测</div>
                    <div class={s.links}>
                        <For each={CHECKS}>
                            {(c) => (
                                <a
                                    class={s.link}
                                    href={c.url}
                                    target="_blank"
                                    rel="noopener noreferrer"
                                >
                                    {c.label}
                                </a>
                            )}
                        </For>
                    </div>
                    <p class={s.note}>
                        网络层开关在 raw 表层拦截（早于系统 REDIRECT），点一次落一次盘。
                    </p>
                </div>
            </div>
        </div>
    );
};
