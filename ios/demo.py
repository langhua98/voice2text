p='ios/BigTalk/Sources/BigTalkApp.swift'; s=open(p,encoding='utf-8',newline='').read()
a='            speaker.onDone = {'
assert s.count(a)==1
s=s.replace(a,"""            let d = UserDefaults.standard
            if let j = d.string(forKey: "demoMsgs") { msgs = j.split(separator: "|").map { Msg(text: String($0.dropFirst()), typed: $0.first == "T") } }
            if d.bool(forKey: "demoRun") { listener.running = true; listener.level = 0.6 }
            if let t = d.string(forKey: "demoLive") { listener.partial = t; listener.sure = d.integer(forKey: "demoSure") }
            if d.bool(forKey: "demoFlip") { flipped = true }
            if d.bool(forKey: "demoErr") { listener.error = "麦克风没有声音进来，点一下重新开始" }
"""+a)
open(p,'w',encoding='utf-8',newline='').write(s)
