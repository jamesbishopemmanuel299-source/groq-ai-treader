// CREOVOX AI MULTI-MARKET MT5 DEMO EXPERT ADVISOR
// Scans every symbol enabled in MT5 Market Watch. Demo accounts only.
// TP1: move stop to breakeven. TP2: lock TP1. TP3: broker-side final target.
#property strict
#property version "2.0"
#include <Trade/Trade.mqh>
CTrade trade;

input string ApiBaseUrl = "https://groq-ai-treader.onrender.com";
input ENUM_TIMEFRAMES ScanTimeframe = PERIOD_H1;
input double RiskPercent = 0.25;
input double MaxDailyLossPercent = 1.0;
input int MaxOpenPositions = 3;
input int PollSeconds = 30;
input ulong MagicNumber = 28112026;
input int DeviationPoints = 30;
input int MinConfidence = 60;

int dayOfYear = -1;
double dayStartEquity = 0;
bool dailyStop = false;

// Runtime settings; defaults come from EA inputs and may be overridden by XML.
string gApiBaseUrl;
double gRiskPercent;
double gMaxDailyLossPercent;
int gMaxOpenPositions;
int gPollSeconds;
int gMinConfidence;

string XmlTagValue(string xml,string tag)
{
   string openTag="<"+tag+">", closeTag="</"+tag+">";
   int p=StringFind(xml,openTag);
   if(p<0) return "";
   p+=StringLen(openTag);
   int e=StringFind(xml,closeTag,p);
   if(e<0) return "";
   return StringSubstr(xml,p,e-p);
}
bool LoadXmlConfig()
{
   gApiBaseUrl=ApiBaseUrl;
   gRiskPercent=RiskPercent;
   gMaxDailyLossPercent=MaxDailyLossPercent;
   gMaxOpenPositions=MaxOpenPositions;
   gPollSeconds=PollSeconds;
   gMinConfidence=MinConfidence;
   int h=FileOpen("CREOVOX_AI_Demo.xml",FILE_READ|FILE_TXT|FILE_ANSI);
   if(h==INVALID_HANDLE)
   {
      Print("XML config not found in MQL5/Files. Using EA input defaults.");
      return true;
   }
   string xml="";
   while(!FileIsEnding(h)) xml+=FileReadString(h)+"\\n";
   FileClose(h);
   string v;
   v=XmlTagValue(xml,"ApiBaseUrl"); if(v!="") gApiBaseUrl=v;
   v=XmlTagValue(xml,"RiskPercent"); if(v!="") gRiskPercent=StringToDouble(v);
   v=XmlTagValue(xml,"MaxDailyLossPercent"); if(v!="") gMaxDailyLossPercent=StringToDouble(v);
   v=XmlTagValue(xml,"MaxOpenPositions"); if(v!="") gMaxOpenPositions=(int)StringToInteger(v);
   v=XmlTagValue(xml,"PollSeconds"); if(v!="") gPollSeconds=(int)StringToInteger(v);
   v=XmlTagValue(xml,"MinConfidence"); if(v!="") gMinConfidence=(int)StringToInteger(v);
   if(gRiskPercent<=0 || gMaxDailyLossPercent<=0 || gMaxOpenPositions<1 ||
      gPollSeconds<15 || gMinConfidence<0 || gMinConfidence>100 ||
      StringFind(gApiBaseUrl,"https://")!=0)
   {
      Print("Invalid XML settings. EA initialization stopped.");
      return false;
   }
   Print("CREOVOX XML settings loaded successfully.");
   return true;
}

string JsonNumber(string body, string key)
{
   string token = "\""+key+"\":";
   int p=StringFind(body,token);
   if(p<0) return "";
   p+=StringLen(token);
   while(p<StringLen(body) && StringGetCharacter(body,p)==' ') p++;
   int e=p;
   while(e<StringLen(body))
   {
      ushort c=StringGetCharacter(body,e);
      if((c>='0' && c<='9') || c=='-' || c=='.' || c=='e' || c=='E' || c=='+') e++;
      else break;
   }
   return StringSubstr(body,p,e-p);
}
string JsonString(string body,string key)
{
   string token="\""+key+"\":\"";
   int p=StringFind(body,token);
   if(p<0) return "";
   p+=StringLen(token);
   int e=StringFind(body,"\"",p);
   if(e<0) return "";
   return StringSubstr(body,p,e-p);
}
double ReadNum(string body,string key)
{
   string v=JsonNumber(body,key);
   if(v=="") return 0.0;
   return StringToDouble(v);
}
bool IsDemoAccount()
{
   return AccountInfoInteger(ACCOUNT_TRADE_MODE)==ACCOUNT_TRADE_MODE_DEMO;
}
void UpdateDailyGuard()
{
   MqlDateTime dt; TimeToStruct(TimeCurrent(),dt);
   if(dayOfYear!=dt.day_of_year)
   {
      dayOfYear=dt.day_of_year;
      dayStartEquity=AccountInfoDouble(ACCOUNT_EQUITY);
      dailyStop=false;
   }
   if(dayStartEquity>0)
   {
      double lossPct=(dayStartEquity-AccountInfoDouble(ACCOUNT_EQUITY))/dayStartEquity*100.0;
      if(lossPct>=gMaxDailyLossPercent) dailyStop=true;
   }
}
int CountMyPositions()
{
   int count=0;
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket>0 && (ulong)PositionGetInteger(POSITION_MAGIC)==MagicNumber) count++;
   }
   return count;
}
bool HasMyPosition(string symbol)
{
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket>0 && PositionGetString(POSITION_SYMBOL)==symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC)==MagicNumber) return true;
   }
   return false;
}
double NormalizeVolume(string symbol,double lots)
{
   double step=SymbolInfoDouble(symbol,SYMBOL_VOLUME_STEP);
   double minLot=SymbolInfoDouble(symbol,SYMBOL_VOLUME_MIN);
   double maxLot=SymbolInfoDouble(symbol,SYMBOL_VOLUME_MAX);
   if(step<=0 || minLot<=0) return 0;
   lots=MathFloor(lots/step)*step;
   lots=MathMin(lots,maxLot);
   if(lots<minLot) return 0;
   int digits=2;
   if(step>=1.0) digits=0;
   else if(step>=0.1) digits=1;
   else if(step>=0.01) digits=2;
   else if(step>=0.001) digits=3;
   else digits=4;
   return NormalizeDouble(lots,digits);
}
double CalculateLots(string symbol,double entry,double sl)
{
   double equity=AccountInfoDouble(ACCOUNT_EQUITY);
   double riskMoney=equity*gRiskPercent/100.0;
   double tickSize=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_SIZE);
   double tickValue=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_VALUE_LOSS);
   if(tickValue<=0) tickValue=SymbolInfoDouble(symbol,SYMBOL_TRADE_TICK_VALUE);
   double distance=MathAbs(entry-sl);
   if(tickSize<=0 || tickValue<=0 || distance<=0 || riskMoney<=0) return 0;
   double lossPerLot=(distance/tickSize)*tickValue;
   if(lossPerLot<=0) return 0;
   return NormalizeVolume(symbol,riskMoney/lossPerLot);
}
string BarKey(string symbol)
{
   return "CVAI_"+IntegerToString((long)AccountInfoInteger(ACCOUNT_LOGIN))+"_"+symbol+"_bar";
}
bool GetSnapshot(string symbol,string &payload,datetime &closedBar)
{
   closedBar=iTime(symbol,ScanTimeframe,1);
   if(closedBar<=0) return false;
   int hFast=iMA(symbol,ScanTimeframe,9,0,MODE_EMA,PRICE_CLOSE);
   int hSlow=iMA(symbol,ScanTimeframe,21,0,MODE_EMA,PRICE_CLOSE);
   int hRsi=iRSI(symbol,ScanTimeframe,14,PRICE_CLOSE);
   int hAtr=iATR(symbol,ScanTimeframe,14);
   if(hFast==INVALID_HANDLE || hSlow==INVALID_HANDLE || hRsi==INVALID_HANDLE || hAtr==INVALID_HANDLE)
   {
      if(hFast!=INVALID_HANDLE) IndicatorRelease(hFast);
      if(hSlow!=INVALID_HANDLE) IndicatorRelease(hSlow);
      if(hRsi!=INVALID_HANDLE) IndicatorRelease(hRsi);
      if(hAtr!=INVALID_HANDLE) IndicatorRelease(hAtr);
      return false;
   }
   double a[],b[],r[],t[];
   ArraySetAsSeries(a,true); ArraySetAsSeries(b,true); ArraySetAsSeries(r,true); ArraySetAsSeries(t,true);
   bool ok=CopyBuffer(hFast,0,1,1,a)==1 && CopyBuffer(hSlow,0,1,1,b)==1 &&
           CopyBuffer(hRsi,0,1,1,r)==1 && CopyBuffer(hAtr,0,1,1,t)==1;
   IndicatorRelease(hFast); IndicatorRelease(hSlow); IndicatorRelease(hRsi); IndicatorRelease(hAtr);
   double close1=iClose(symbol,ScanTimeframe,1);
   if(!ok || close1<=0 || t[0]<=0) return false;
   string trend=(a[0]>b[0] ? "BULLISH" : (a[0]<b[0] ? "BEARISH" : "NEUTRAL"));
   payload=StringFormat("{\"symbol\":\"%s\",\"timeframe\":\"%s\",\"price\":%.10f,\"ema9\":%.10f,\"ema21\":%.10f,\"rsi14\":%.4f,\"atr14\":%.10f,\"trend\":\"%s\",\"change_24h_pct\":0}",
      symbol,EnumToString(ScanTimeframe),close1,a[0],b[0],r[0],t[0],trend);
   return true;
}
void ManageTargets()
{
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket==0 || (ulong)PositionGetInteger(POSITION_MAGIC)!=MagicNumber) continue;
      string symbol=PositionGetString(POSITION_SYMBOL);
      long type=PositionGetInteger(POSITION_TYPE);
      double entry=PositionGetDouble(POSITION_PRICE_OPEN);
      double sl=PositionGetDouble(POSITION_SL);
      double tp=PositionGetDouble(POSITION_TP);
      string k1="CVAI_T1_"+(string)ticket;
      string k2="CVAI_T2_"+(string)ticket;
      string ks="CVAI_STAGE_"+(string)ticket;
      if(!GlobalVariableCheck(k1) || !GlobalVariableCheck(k2)) continue;
      double t1=GlobalVariableGet(k1),t2=GlobalVariableGet(k2);
      int stage=GlobalVariableCheck(ks)?(int)GlobalVariableGet(ks):0;
      double bid=SymbolInfoDouble(symbol,SYMBOL_BID);
      double ask=SymbolInfoDouble(symbol,SYMBOL_ASK);
      bool hit1=(type==POSITION_TYPE_BUY ? bid>=t1 : ask<=t1);
      bool hit2=(type==POSITION_TYPE_BUY ? bid>=t2 : ask<=t2);
      int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
      if(stage<1 && hit1)
      {
         double newSL=NormalizeDouble(entry,digits);
         bool improves=(type==POSITION_TYPE_BUY ? (sl==0 || newSL>sl) : (sl==0 || newSL<sl));
         if(improves && trade.PositionModify(ticket,newSL,tp))
         {
            GlobalVariableSet(ks,1);
            Print(symbol," TP1 reached: stop moved to breakeven.");
            stage=1;
         }
      }
      if(stage<2 && hit2)
      {
         double newSL=NormalizeDouble(t1,digits);
         bool improves=(type==POSITION_TYPE_BUY ? (sl==0 || newSL>sl) : (sl==0 || newSL<sl));
         if(improves && trade.PositionModify(ticket,newSL,tp))
         {
            GlobalVariableSet(ks,2);
            Print(symbol," TP2 reached: stop moved to lock TP1.");
         }
      }
   }
}
void AnalyzeSymbol(string symbol)
{
   if(!SymbolSelect(symbol,true) || HasMyPosition(symbol)) return;
   string key=BarKey(symbol);
   datetime barTime=0;
   string payload;
   if(!GetSnapshot(symbol,payload,barTime)) return;
   if(GlobalVariableCheck(key) && (datetime)GlobalVariableGet(key)>=barTime) return;

   char data[],result[];
   StringToCharArray(payload,data,0,WHOLE_ARRAY,CP_UTF8);
   string headers="Content-Type: application/json\r\n";
   string responseHeaders;
   ResetLastError();
   int status=WebRequest("POST",gApiBaseUrl+"/api/mt5/analyze",headers,45000,data,result,responseHeaders);
   if(status!=200)
   {
      Print(symbol," CREOVOX API failed. HTTP=",status," error=",GetLastError());
      return;
   }
   string body=CharArrayToString(result,0,-1,CP_UTF8);
   GlobalVariableSet(key,(double)barTime); // one AI decision per completed candle
   string action=JsonString(body,"action");
   double confidence=ReadNum(body,"confidence");
   double sl=ReadNum(body,"stop_loss");
   double tp1=ReadNum(body,"take_profit_1");
   double tp2=ReadNum(body,"take_profit_2");
   double tp3=ReadNum(body,"take_profit_3");
   if(action!="BUY" && action!="SELL") { Print(symbol," AI decision: WAIT."); return; }
   if(confidence<gMinConfidence || sl<=0 || tp1<=0 || tp2<=0 || tp3<=0)
   {
      Print(symbol," signal rejected: confidence or price levels invalid.");
      return;
   }
   if(CountMyPositions()>=gMaxOpenPositions) { Print("Maximum open CREOVOX positions reached."); return; }
   double ask=SymbolInfoDouble(symbol,SYMBOL_ASK);
   double bid=SymbolInfoDouble(symbol,SYMBOL_BID);
   double current=(action=="BUY"?ask:bid);
   if(current<=0) return;
   if(action=="BUY" && !(sl<current && tp1>current && tp2>tp1 && tp3>tp2)) return;
   if(action=="SELL" && !(sl>current && tp1<current && tp2<tp1 && tp3<tp2)) return;
   double lots=CalculateLots(symbol,current,sl);
   if(lots<=0) { Print(symbol," rejected: volume below broker minimum or tick values unavailable."); return; }

   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(DeviationPoints);
   trade.SetTypeFillingBySymbol(symbol);
   int digits=(int)SymbolInfoInteger(symbol,SYMBOL_DIGITS);
   sl=NormalizeDouble(sl,digits);
   tp1=NormalizeDouble(tp1,digits);
   tp2=NormalizeDouble(tp2,digits);
   tp3=NormalizeDouble(tp3,digits);
   bool sent=false;
   if(action=="BUY") sent=trade.Buy(lots,symbol,0,sl,tp3,"CREOVOX AI multi-market demo");
   else sent=trade.Sell(lots,symbol,0,sl,tp3,"CREOVOX AI multi-market demo");
   if(!sent)
   {
      Print(symbol," order rejected: ",trade.ResultRetcode()," ",trade.ResultRetcodeDescription());
      return;
   }
   // Save intermediate targets to manage protective stop movement.
   for(int i=PositionsTotal()-1;i>=0;i--)
   {
      ulong ticket=PositionGetTicket(i);
      if(ticket>0 && PositionGetString(POSITION_SYMBOL)==symbol &&
         (ulong)PositionGetInteger(POSITION_MAGIC)==MagicNumber)
      {
         GlobalVariableSet("CVAI_T1_"+(string)ticket,tp1);
         GlobalVariableSet("CVAI_T2_"+(string)ticket,tp2);
         GlobalVariableSet("CVAI_STAGE_"+(string)ticket,0);
      }
   }
   Print("DEMO ",symbol," ",action," lots=",lots," SL=",sl," TP1=",tp1," TP2=",tp2," TP3=",tp3);
}
void OnTimer()
{
   if(!IsDemoAccount()) { Print("Safety stop: CREOVOX only trades MT5 DEMO accounts."); return; }
   UpdateDailyGuard();
   ManageTargets();
   if(dailyStop) { Print("Daily loss limit reached. New trades paused until next server day."); return; }
   int total=SymbolsTotal(true);
   for(int i=0;i<total;i++)
   {
      if(CountMyPositions()>=gMaxOpenPositions) break;
      string symbol=SymbolName(i,true);
      if(symbol!="") AnalyzeSymbol(symbol);
   }
}
int OnInit()
{
   if(!IsDemoAccount()) { Print("Initialization blocked: demo account required."); return INIT_FAILED; }
   if(!LoadXmlConfig()) return INIT_PARAMETERS_INCORRECT;
   trade.SetExpertMagicNumber(MagicNumber);
   EventSetTimer(MathMax(15,gPollSeconds));
   UpdateDailyGuard();
   Print("CREOVOX multi-market demo EA started. Scanning all visible Market Watch symbols.");
   Print("Add the Render URL to MT5 Tools > Options > Expert Advisors > Allow WebRequest: ",ApiBaseUrl);
   return INIT_SUCCEEDED;
}
void OnDeinit(const int reason) { EventKillTimer(); }
void OnTick() {}
